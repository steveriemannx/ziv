//! Font measurement and software text rasterization interface.
//!
//! `Engine` is a small borrowed vtable over a platform font service. All
//! coordinates and metrics are logical units. `DrawOptions.scale` is the
//! number of physical pixels per logical unit; rasterization uses physical
//! pixels while callers keep layout in logical units.
//!
//! The built-in `BitmapEngine` wraps `bitmap_font.zig` and works on every
//! host. Native services (for example `platform/coretext.zig` on macOS, which
//! uses system fonts and cascade fallback without font files) provide their
//! own engine while keeping this module headless and platform independent.
//!
//! Ownership and lifetime:
//! - An `Engine` borrows its `context`; the context must stay valid for every
//!   call made through the engine.
//! - `text` slices are borrowed only for the duration of a call.
//! - `draw` borrows the target surface only for that call and never retains it.
//! - Callbacks must not re-enter the same engine or mutate the target surface
//!   through another path.
//!
//! Coordinates:
//! - `measure(text, size, scale)` returns logical extents; `size` is a logical
//!   font size and non-finite or non-positive values measure as zero.
//! - `draw(surface, text, x, y, options)` places the top-left of the text line
//!   box at logical `(x, y)`. The line box is `line_height` tall; glyphs are
//!   drawn with the ascent inside it. `clip`, when present, is a logical
//!   rectangle intersected with the surface bounds.
//! - Non-finite or non-positive `scale` values are normalized to 1.
//! - Drawing is straight-alpha source-over onto RGBA8888 pixels via
//!   `software.blendOver`; pixels outside the surface or clip are untouched.

const std = @import("std");
const geometry = @import("geometry.zig");
const paint = @import("paint.zig");
const software = @import("software.zig");
const bitmap_font = @import("bitmap_font.zig");
const text_mod = @import("text.zig");

pub const Size = geometry.Size;
pub const Rect = geometry.Rect;
pub const Color = paint.Color;
pub const Surface = software.Surface;

/// Logical text box metrics for one line at a given font size and scale.
pub const TextMetrics = struct {
    /// Advance width of the text; zero for empty text.
    width: f32 = 0,
    /// Line box height, equal to `line_height`.
    height: f32 = 0,
    /// Distance from the line-box top to the baseline.
    ascent: f32 = 0,
    /// Distance from the baseline to the line-box bottom.
    descent: f32 = 0,
    /// Full line advance including any leading.
    line_height: f32 = 0,
};

pub const DrawOptions = struct {
    /// Logical font size. Non-finite or non-positive values draw nothing.
    size: f32,
    /// Device pixels per logical unit. Normalized to 1 when invalid.
    scale: f32 = 1,
    color: Color,
    /// Optional logical clip rectangle; intersected with the surface bounds.
    clip: ?Rect = null,
};

pub const VTable = struct {
    /// Measures one line of `text` without drawing.
    measure: *const fn (context: *anyopaque, text: []const u8, size: f32, scale: f32) TextMetrics,
    /// Returns line-box metrics with zero width (used for empty lines and
    /// line height for wrapping).
    line_metrics: *const fn (context: *anyopaque, size: f32, scale: f32) TextMetrics,
    /// Draws one line of `text` at logical coordinates `(x, y)`.
    draw: *const fn (
        context: *anyopaque,
        surface: Surface,
        text: []const u8,
        x: f32,
        y: f32,
        options: DrawOptions,
    ) void,
};

/// Borrowed font engine value. Copying the value copies the borrowing handle.
pub const Engine = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub fn measure(self: Engine, text: []const u8, size: f32, scale: f32) TextMetrics {
        if (!validSize(size)) return .{};
        return self.vtable.measure(self.context, text, size, normalizeScale(scale));
    }

    pub fn lineMetrics(self: Engine, size: f32, scale: f32) TextMetrics {
        if (!validSize(size)) return .{};
        return self.vtable.line_metrics(self.context, size, normalizeScale(scale));
    }

    pub fn draw(
        self: Engine,
        surface: Surface,
        text: []const u8,
        x: f32,
        y: f32,
        options: DrawOptions,
    ) void {
        if (!validSize(options.size) or options.color.a == 0) return;
        if (!std.math.isFinite(x) or !std.math.isFinite(y)) return;
        var normalized = options;
        normalized.scale = normalizeScale(options.scale);
        self.vtable.draw(self.context, surface, text, x, y, normalized);
    }
};

fn validSize(size: f32) bool {
    return std.math.isFinite(size) and size > 0;
}

fn normalizeScale(scale: f32) f32 {
    if (!std.math.isFinite(scale) or scale <= 0) return 1;
    return scale;
}

fn bitmapPixelScale(size: f32, scale: f32) u32 {
    const raw = size * scale / @as(f32, @floatFromInt(bitmap_font.glyph_height));
    if (!std.math.isFinite(raw) or raw <= 1) return 1;
    const rounded = @round(raw);
    if (rounded >= 64) return 64;
    if (rounded < 1) return 1;
    return @intFromFloat(rounded);
}

fn bitmapMetrics(size: f32, scale: f32) TextMetrics {
    if (!validSize(size)) return .{};
    const s = normalizeScale(scale);
    const px = bitmapPixelScale(size, s);
    const glyph = @as(f32, @floatFromInt(px)) / s;
    const ascent = glyph * @as(f32, @floatFromInt(bitmap_font.glyph_height));
    const descent = glyph * 2;
    const line_height = ascent + descent;
    return .{
        .width = 0,
        .height = line_height,
        .ascent = ascent,
        .descent = descent,
        .line_height = line_height,
    };
}

fn bitmapMeasure(context: *anyopaque, text: []const u8, size: f32, scale: f32) TextMetrics {
    _ = context;
    var metrics = bitmapMetrics(size, scale);
    if (text.len == 0) return metrics;
    const s = normalizeScale(scale);
    const px = bitmapPixelScale(size, s);
    const measured = bitmap_font.measure(text, px);
    metrics.width = measured.width / s;
    return metrics;
}

fn bitmapLineMetrics(context: *anyopaque, size: f32, scale: f32) TextMetrics {
    _ = context;
    return bitmapMetrics(size, scale);
}

fn bitmapDraw(
    context: *anyopaque,
    surface: Surface,
    text: []const u8,
    x: f32,
    y: f32,
    options: DrawOptions,
) void {
    _ = context;
    if (text.len == 0 or surface.width == 0 or surface.height == 0) return;
    const s = normalizeScale(options.scale);
    const px = bitmapPixelScale(options.size, s);

    const physical_x = roundToI32(x * s);
    const physical_y = roundToI32(y * s);
    const clip = clipRectForSurface(surface, s, options.clip) orelse return;
    var target = surface;
    bitmap_font.drawClipped(&target, text, physical_x, physical_y, options.color, px, clip);
}

fn roundToI32(value: f32) i32 {
    if (!std.math.isFinite(value)) return 0;
    const limit: f32 = 1.0e9;
    const clamped = if (value > limit) limit else if (value < -limit) -limit else value;
    return @intFromFloat(@round(clamped));
}

/// Computes the physical pixel clip rectangle for a surface and logical clip.
/// Returns null when the resulting clip is empty.
fn clipRectForSurface(surface: Surface, scale: f32, logical_clip: ?Rect) ?Rect {
    const clip = logical_clip orelse Rect{
        .x = 0,
        .y = 0,
        .width = @floatFromInt(surface.width),
        .height = @floatFromInt(surface.height),
    };
    if (!paint.isDrawableRect(clip)) return null;
    const physical = if (logical_clip != null) Rect{
        .x = clip.x * scale,
        .y = clip.y * scale,
        .width = clip.width * scale,
        .height = clip.height * scale,
    } else clip;
    if (!paint.isDrawableRect(physical)) return null;
    const surface_rect = Rect{
        .x = 0,
        .y = 0,
        .width = @floatFromInt(surface.width),
        .height = @floatFromInt(surface.height),
    };
    return physical.intersection(surface_rect);
}

/// Built-in bitmap font engine backed by `bitmap_font.zig`.
///
/// Keep the value at a stable address while an `Engine` returned by `engine()`
/// is in use; the engine borrows `self` as its context. The bitmap engine does
/// not allocate, retains no state and covers printable ASCII with `?` fallback.
pub const BitmapEngine = struct {
    marker: u8 = 0,

    pub fn init() BitmapEngine {
        return .{};
    }

    pub fn engine(self: *BitmapEngine) Engine {
        return .{
            .context = @ptrCast(self),
            .vtable = &bitmap_vtable,
        };
    }
};

const bitmap_vtable = VTable{
    .measure = bitmapMeasure,
    .line_metrics = bitmapLineMetrics,
    .draw = bitmapDraw,
};

/// Adapter that exposes a `font.Engine` as `text.Metrics` so headless wrapping
/// can use real font advances.
///
/// Keep the adapter at a stable address while the returned `text.Metrics` value
/// is in use; callbacks borrow `self`, while the engine's context remains
/// borrowed from the caller.
pub const TextMetricsAdapter = struct {
    engine: Engine,
    size: f32,
    scale: f32 = 1,

    pub fn metrics(self: *const TextMetricsAdapter) text_mod.Metrics {
        const line = self.engine.lineMetrics(self.size, self.scale);
        return .{
            .context = @ptrCast(@constCast(self)),
            .measure = clusterMeasure,
            .advance = codepointAdvance,
            .ascent = line.ascent,
            .descent = line.descent,
            .line_height = line.line_height,
            .tab_columns = 4,
        };
    }

    fn clusterMeasure(context: *anyopaque, text: []const u8) f32 {
        const self: *const TextMetricsAdapter = @ptrCast(@alignCast(context));
        return self.engine.measure(text, self.size, self.scale).width;
    }

    fn codepointAdvance(context: *anyopaque, codepoint: u21) f32 {
        const self: *const TextMetricsAdapter = @ptrCast(@alignCast(context));
        var bytes: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(codepoint, &bytes) catch return 0;
        return self.engine.measure(bytes[0..len], self.size, self.scale).width;
    }
};

const testing = @import("std").testing;

test "bitmap engine measures consistently across device scales" {
    var bitmap = fontBitmapForTest();
    const engine = bitmap.engine();
    const one = engine.measure("Hello", 14, 1);
    const two = engine.measure("Hello", 14, 2);
    try testing.expect(one.width > 0);
    try testing.expectApproxEqAbs(one.width, two.width, 0.001);
    try testing.expectApproxEqAbs(one.line_height, two.line_height, 0.001);
    try testing.expect(one.height == one.line_height);
    try testing.expectApproxEqAbs(one.ascent + one.descent, one.line_height, 0.001);
}

test "bitmap engine sanitizes invalid sizes and draws clipped color" {
    var bitmap = fontBitmapForTest();
    const engine = bitmap.engine();
    try testing.expectEqual(@as(f32, 0), engine.measure("x", 0, 1).width);
    try testing.expectEqual(@as(f32, 0), engine.lineMetrics(-4, 1).height);
    try testing.expectEqual(@as(f32, 0), engine.measure("x", std.math.nan(f32), 1).width);

    var pixels: [64 * 32 * 4]u8 = @splat(0);
    const surface = try Surface.init(&pixels, 64, 32, 64 * 4);
    engine.draw(surface, "Hello", 4, 4, .{
        .size = 14,
        .scale = 1,
        .color = Color.rgb(255, 255, 255),
        .clip = .{ .x = 4, .y = 4, .width = 16, .height = 18 },
    });
    var painted_inside = false;
    var painted_outside = false;
    for (0..32) |y| {
        for (0..64) |x| {
            const offset = y * surface.stride + x * 4;
            const written = pixels[offset] != 0 or pixels[offset + 1] != 0 or pixels[offset + 2] != 0;
            if (!written) continue;
            if (x >= 4 and x < 20 and y >= 4 and y < 22) painted_inside = true else painted_outside = true;
        }
    }
    try testing.expect(painted_inside);
    try testing.expect(!painted_outside);

    // Invalid scale is normalized to 1 instead of dividing by zero.
    engine.draw(surface, "x", 0, 0, .{ .size = 14, .scale = 0, .color = Color.rgb(1, 2, 3) });
}

test "bitmap engine line metrics agree with empty text and normalize invalid scales" {
    var bitmap = fontBitmapForTest();
    const engine = bitmap.engine();
    const line = engine.lineMetrics(14, 1);
    try testing.expectEqual(@as(f32, 0), line.width);
    try testing.expect(line.ascent > 0);
    try testing.expect(line.descent >= 0);
    try testing.expect(line.height == line.line_height);

    const empty = engine.measure("", 14, 1);
    try testing.expectEqual(@as(f32, 0), empty.width);
    try testing.expectApproxEqAbs(line.line_height, empty.line_height, 0.001);
    try testing.expectApproxEqAbs(line.ascent, empty.ascent, 0.001);
    try testing.expectApproxEqAbs(line.descent, empty.descent, 0.001);

    const normal = engine.measure("Hello", 14, 1);
    try testing.expect(normal.width > 0);
    // Invalid scales normalize to 1 for measurement as well as drawing.
    for ([_]f32{ 0, -2, std.math.nan(f32), std.math.inf(f32) }) |scale| {
        const measured = engine.measure("Hello", 14, scale);
        try testing.expectApproxEqAbs(normal.width, measured.width, 0.001);
        try testing.expectApproxEqAbs(normal.line_height, measured.line_height, 0.001);
    }
}

test "text metrics adapter measures UTF-8 clusters and controls" {
    var bitmap = fontBitmapForTest();
    const engine = bitmap.engine();
    var adapter = fontTextMetricsForTest(engine, 14, 2);
    const metrics = adapter.metrics();
    const measured = metrics.measure(metrics.context, "A");
    try testing.expect(measured > 0);
    const emoji = metrics.advance(metrics.context, 0x4E2D);
    try testing.expect(emoji > 0);
    var monospace_like = text_mod.Monospace{ .advance_width = 1, .line_height = 10 };
    _ = &monospace_like;
}

fn fontBitmapForTest() BitmapEngine {
    return BitmapEngine.init();
}

fn fontTextMetricsForTest(engine: Engine, size: f32, scale: f32) TextMetricsAdapter {
    return .{ .engine = engine, .size = size, .scale = scale };
}
