//! macOS CoreText system font service adapter for `font.Engine`.
//!
//! This module is the Zig side of the frozen C shim in
//! `platform/macos/coretext.h`. It uses explicit `extern "c"` declarations so
//! the Zig code does not depend on SDK headers; only the native macOS build
//! links `coretext.m` and the CoreText/CoreGraphics/Foundation frameworks.
//! Headless builds never import this file.
//!
//! ## API and borrowing
//!
//! ```zig
//! var coretext_engine = try coretext.Engine.init();
//! defer coretext_engine.deinit();
//! const font_engine = coretext_engine.font(); // `.engine()` is an alias
//! ```
//!
//! `Engine.init` allocates an opaque native handle; `deinit` releases it and is
//! idempotent. The handle is the `font.Engine` context, not a pointer to the
//! `Engine` wrapper, so moving the wrapper by value keeps already-returned
//! `font.Engine` values valid. A returned `font.Engine` borrows the native
//! handle and becomes invalid at `Engine.deinit`; calling `font()` on an
//! uninitialized or deinitialized wrapper returns a safe zero-metric/no-op
//! engine. Text slices, draw options and target surfaces are borrowed only for
//! the duration of a call.
//!
//! ## Threading and memory
//!
//! CoreText and the shim are main-thread only. The native engine owns one
//! reusable 8-bit coverage-mask buffer that grows with `realloc` and is freed
//! by `deinit`; it is not reentrant and must not be used from two draws at
//! once. Each draw rasterizes glyph coverage into that mask, then composites
//! it into the caller's RGBA8888 straight-alpha surface through
//! `software.blendOver`, so pixels outside the surface and logical clip and
//! stride padding remain untouched. Zero steady-state allocation after the
//! mask buffer reaches the largest visible glyph box except for per-call
//! temporaries inside CoreText/CoreGraphics, which are released before return.
//!
//! ## Metrics, scale and limitations
//!
//! Fonts are the system UI font with CoreText cascade fallback for CJK and
//! other scripts; no bundled font files are used. `size` is logical and
//! `scale` is physical pixels per logical unit; metrics are returned in logical
//! units while glyphs are shaped and rasterized at `size * scale` physical
//! points. Measurements match rasterization at the same scale, but the macOS
//! system font applies optical sizing/tracking at larger physical sizes, so
//! logical widths can differ slightly (a few percent) between device scales;
//! layout should use the same scale as drawing. Physical font sizes are
//! clamped to 16384 px for pathological finite sizes, and malformed UTF-8
//! measures zero width and draws nothing.
//! Lines are single-line only: tabs/newlines are not expanded or wrapped, and
//! glyph ink may extend slightly outside the nominal ascent/descent line box
//! (it is clipped to the surface and requested logical clip, not to the line
//! box). Antialiasing uses grayscale coverage without font smoothing.

const std = @import("std");
const font_mod = @import("../font.zig");
const paint = @import("../paint.zig");
const software = @import("../software.zig");

/// Opaque native engine handle from `platform/macos/coretext.h`.
const NativeEngine = opaque {};

/// Mirrors `ZivCoreTextMetrics` in `platform/macos/coretext.h`.
const NativeMetrics = extern struct {
    width: f64,
    height: f64,
    ascent: f64,
    descent: f64,
    line_height: f64,
};

/// Mirrors `ZivCoreTextMask` in `platform/macos/coretext.h`.
const NativeMask = extern struct {
    pixels: ?[*]const u8,
    x: i32,
    y: i32,
    width: i32,
    height: i32,
};

/// Explicit declarations mirroring `platform/macos/coretext.h`.
const native = struct {
    extern "c" fn ziv_coretext_engine_create() ?*NativeEngine;
    extern "c" fn ziv_coretext_engine_destroy(engine: ?*NativeEngine) void;
    extern "c" fn ziv_coretext_measure(
        engine: ?*const NativeEngine,
        text: ?[*]const u8,
        text_len: usize,
        font_size: f64,
        scale: f64,
        out_metrics: *NativeMetrics,
    ) c_int;
    extern "c" fn ziv_coretext_line_metrics(
        engine: ?*const NativeEngine,
        font_size: f64,
        scale: f64,
        out_metrics: *NativeMetrics,
    ) c_int;
    extern "c" fn ziv_coretext_rasterize(
        engine: ?*NativeEngine,
        text: ?[*]const u8,
        text_len: usize,
        logical_x: f64,
        logical_y: f64,
        logical_size: f64,
        scale: f64,
        clip_x0: i32,
        clip_y0: i32,
        clip_x1: i32,
        clip_y1: i32,
        out_mask: *NativeMask,
    ) c_int;
};

/// Sentinel used when `font()` is called on an uninitialized/deinitialized
/// wrapper. Its address only needs to be distinguishable from real handles.
var empty_context: u8 = 0;

/// Move-safe CoreText engine wrapper.
///
/// The native handle is owned by this value; `deinit` frees it and clears the
/// handle so a second `deinit` is safe. Returned `font.Engine` values borrow
/// the native handle and remain valid across a move of this wrapper, but not
/// past `deinit`.
pub const Engine = struct {
    handle: ?*NativeEngine = null,

    /// Creates the native CoreText engine. Returns `error.InitFailed` when the
    /// shim cannot allocate its handle.
    pub fn init() error{InitFailed}!Engine {
        const handle = native.ziv_coretext_engine_create() orelse return error.InitFailed;
        return .{ .handle = handle };
    }

    /// Releases the native engine and its reusable scratch buffer. Idempotent
    /// and safe on a zero-initialized or moved-from wrapper. Any `font.Engine`
    /// borrowed from this wrapper becomes invalid.
    pub fn deinit(self: *Engine) void {
        if (self.handle) |handle| {
            native.ziv_coretext_engine_destroy(handle);
            self.handle = null;
        }
    }

    /// Returns a borrowed `font.Engine` over the native handle. The result is
    /// tied to `self` only for lifetime purposes: its context is the native
    /// handle so it stays valid if the `Engine` wrapper is moved by value.
    pub fn font(self: *const Engine) font_mod.Engine {
        const context: *anyopaque = if (self.handle) |handle|
            @ptrCast(handle)
        else
            @ptrCast(&empty_context);
        return .{
            .context = context,
            .vtable = &vtable,
        };
    }

    /// Alias for `font()` provided for adapters that prefer `engine()`.
    pub fn engine(self: *const Engine) font_mod.Engine {
        return self.font();
    }
};

fn activeHandle(context: *anyopaque) ?*NativeEngine {
    if (@intFromPtr(context) == @intFromPtr(&empty_context)) return null;
    return @ptrCast(@alignCast(context));
}

const vtable = font_mod.VTable{
    .measure = measure,
    .line_metrics = lineMetrics,
    .draw = draw,
};

fn measure(context: *anyopaque, text: []const u8, size: f32, scale: f32) font_mod.TextMetrics {
    const handle = activeHandle(context) orelse return .{};
    if (!std.math.isFinite(size) or !(size > 0)) return .{};
    const safe_scale = normalizeScale(scale);
    var raw: NativeMetrics = .{
        .width = 0,
        .height = 0,
        .ascent = 0,
        .descent = 0,
        .line_height = 0,
    };
    if (native.ziv_coretext_measure(
        handle,
        textPointer(text),
        text.len,
        @floatCast(size),
        @floatCast(safe_scale),
        &raw,
    ) == 0) return .{};
    return metricsFromNative(raw);
}

fn lineMetrics(context: *anyopaque, size: f32, scale: f32) font_mod.TextMetrics {
    const handle = activeHandle(context) orelse return .{};
    if (!std.math.isFinite(size) or !(size > 0)) return .{};
    const safe_scale = normalizeScale(scale);
    var raw: NativeMetrics = .{
        .width = 0,
        .height = 0,
        .ascent = 0,
        .descent = 0,
        .line_height = 0,
    };
    if (native.ziv_coretext_line_metrics(
        handle,
        @floatCast(size),
        @floatCast(safe_scale),
        &raw,
    ) == 0) return .{};
    return metricsFromNative(raw);
}

fn draw(
    context: *anyopaque,
    surface: font_mod.Surface,
    text: []const u8,
    x: f32,
    y: f32,
    options: font_mod.DrawOptions,
) void {
    if (text.len == 0 or surface.width == 0 or surface.height == 0) return;
    if (options.color.a == 0) return;
    if (!std.math.isFinite(options.size) or !(options.size > 0)) return;
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) return;

    const handle = activeHandle(context) orelse return;
    const scale = normalizeScale(options.scale);
    const clip_box = physicalClipBox(surface, scale, options.clip) orelse return;
    if (clip_box.x0 < 0 or clip_box.y0 < 0) return;
    if (clip_box.x1 > std.math.maxInt(i32) or clip_box.y1 > std.math.maxInt(i32)) return;
    if (clip_box.x0 >= clip_box.x1 or clip_box.y0 >= clip_box.y1) return;

    var raw_mask: NativeMask = .{
        .pixels = null,
        .x = 0,
        .y = 0,
        .width = 0,
        .height = 0,
    };
    if (native.ziv_coretext_rasterize(
        handle,
        textPointer(text),
        text.len,
        @floatCast(x),
        @floatCast(y),
        @floatCast(options.size),
        @floatCast(scale),
        @intCast(clip_box.x0),
        @intCast(clip_box.y0),
        @intCast(clip_box.x1),
        @intCast(clip_box.y1),
        &raw_mask,
    ) == 0) return;

    const mask_pixels = raw_mask.pixels orelse return;
    if (raw_mask.width <= 0 or raw_mask.height <= 0) return;

    // The native shim already intersects the mask with the clip box; validate
    // defensively before indexing the caller's surface.
    if (raw_mask.x < 0 or raw_mask.y < 0) return;
    const mask_x: usize = @intCast(raw_mask.x);
    const mask_y: usize = @intCast(raw_mask.y);
    const mask_width: usize = @intCast(raw_mask.width);
    const mask_height: usize = @intCast(raw_mask.height);
    if (mask_x > surface.width or mask_y > surface.height) return;
    if (mask_width > surface.width - mask_x) return;
    if (mask_height > surface.height - mask_y) return;

    compositeMask(surface, mask_pixels, mask_x, mask_y, mask_width, mask_height, options.color);
}

fn compositeMask(
    surface: font_mod.Surface,
    mask: [*]const u8,
    mask_x: usize,
    mask_y: usize,
    mask_width: usize,
    mask_height: usize,
    color: font_mod.Color,
) void {
    for (0..mask_height) |row| {
        const py = mask_y + row;
        var offset = surface.byteOffset(mask_x, py);
        const mask_row = row * mask_width;
        for (0..mask_width) |column| {
            const coverage = mask[mask_row + column];
            if (coverage != 0) {
                const alpha_value = (@as(u32, color.a) * @as(u32, coverage) + 127) / 255;
                if (alpha_value != 0) {
                    const alpha: u8 = @intCast(alpha_value);
                    const dst = [4]u8{
                        surface.pixels[offset],
                        surface.pixels[offset + 1],
                        surface.pixels[offset + 2],
                        surface.pixels[offset + 3],
                    };
                    const blended = software.blendOver(dst, color.withAlpha(alpha));
                    surface.pixels[offset] = blended[0];
                    surface.pixels[offset + 1] = blended[1];
                    surface.pixels[offset + 2] = blended[2];
                    surface.pixels[offset + 3] = blended[3];
                }
            }
            offset += software.bytes_per_pixel;
        }
    }
}

fn textPointer(text: []const u8) ?[*]const u8 {
    if (text.len == 0) return null;
    return text.ptr;
}

fn normalizeScale(scale: f32) f32 {
    if (!std.math.isFinite(scale) or scale <= 0) return 1;
    return scale;
}

fn metricsFromNative(raw: NativeMetrics) font_mod.TextMetrics {
    const line_height = nonNegativeF32(raw.line_height);
    return .{
        .width = nonNegativeF32(raw.width),
        .height = line_height,
        .ascent = nonNegativeF32(raw.ascent),
        .descent = nonNegativeF32(raw.descent),
        .line_height = line_height,
    };
}

fn nonNegativeF32(value: f64) f32 {
    if (!std.math.isFinite(value) or value <= 0) return 0;
    const narrowed: f32 = @floatCast(value);
    if (!std.math.isFinite(narrowed)) return 0;
    return narrowed;
}

const PixelBox = struct {
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,
};

const Span = struct {
    start: usize,
    end: usize,
};

/// Computes the half-open physical pixel box covered by a logical clip (or the
/// whole surface when no clip was requested). Uses the same pixel-center rule
/// as `software.zig` and `bitmap_font.zig` so clipping matches the software
/// renderer.
fn physicalClipBox(surface: font_mod.Surface, scale: f32, logical_clip: ?font_mod.Rect) ?PixelBox {
    const surface_rect = font_mod.Rect{
        .x = 0,
        .y = 0,
        .width = @floatFromInt(surface.width),
        .height = @floatFromInt(surface.height),
    };
    const physical: font_mod.Rect = if (logical_clip) |clip| blk: {
        if (!paint.isDrawableRect(clip)) return null;
        const scaled = font_mod.Rect{
            .x = clip.x * scale,
            .y = clip.y * scale,
            .width = clip.width * scale,
            .height = clip.height * scale,
        };
        if (!paint.isDrawableRect(scaled)) return null;
        break :blk scaled.intersection(surface_rect) orelse return null;
    } else surface_rect;

    const xs = axisSpan(physical.x, physical.width, surface.width) orelse return null;
    const ys = axisSpan(physical.y, physical.height, surface.height) orelse return null;
    if (xs.start >= xs.end or ys.start >= ys.end) return null;
    if (xs.end > std.math.maxInt(i32) or ys.end > std.math.maxInt(i32)) return null;
    return .{
        .x0 = @intCast(xs.start),
        .y0 = @intCast(ys.start),
        .x1 = @intCast(xs.end),
        .y1 = @intCast(ys.end),
    };
}

fn axisSpan(origin: f32, extent: f32, limit: usize) ?Span {
    if (!std.math.isFinite(origin) or !std.math.isFinite(extent)) return null;
    if (!(extent > 0)) return null;

    // Use f64 so large finite f32 rectangles clamp safely before conversion.
    const first_edge: f64 = @floatCast(origin);
    const last_edge: f64 = first_edge + @as(f64, @floatCast(extent));
    const limit_f: f64 = @floatFromInt(limit);

    // Pixel centers are at x + 0.5: a pixel is covered when its center lies in
    // [origin, origin + extent), i.e. integers in [ceil(origin - 0.5),
    // ceil(origin + extent - 0.5)).
    const first_f = @max(@ceil(first_edge - 0.5), 0.0);
    const last_f = @min(@ceil(last_edge - 0.5), limit_f);
    if (!(last_f > first_f)) return null;

    const start: usize = @intFromFloat(first_f);
    const end: usize = @min(@as(usize, @intFromFloat(last_f)), limit);
    if (start >= end) return null;
    return .{ .start = start, .end = end };
}

const testing = std.testing;

fn fillSurface(surface: font_mod.Surface, color: font_mod.Color) void {
    for (0..surface.height) |y| {
        var offset = surface.byteOffset(0, y);
        for (0..surface.width) |_| {
            surface.pixels[offset] = color.r;
            surface.pixels[offset + 1] = color.g;
            surface.pixels[offset + 2] = color.b;
            surface.pixels[offset + 3] = color.a;
            offset += software.bytes_per_pixel;
        }
    }
}

fn pixelEquals(surface: font_mod.Surface, x: usize, y: usize, color: font_mod.Color) bool {
    const bytes = surface.getPixel(x, y);
    return bytes[0] == color.r and bytes[1] == color.g and
        bytes[2] == color.b and bytes[3] == color.a;
}

test "coretext engine initializes, reports line metrics and is move-safe" {
    var core = try Engine.init();
    defer core.deinit();
    try testing.expect(core.handle != null);

    const engine = core.font();
    const alias = core.engine();
    try testing.expectEqual(@intFromPtr(engine.context), @intFromPtr(alias.context));

    const line = engine.lineMetrics(16, 1);
    try testing.expectEqual(@as(f32, 0), line.width);
    try testing.expect(line.ascent > 0);
    try testing.expect(line.descent >= 0);
    try testing.expect(line.line_height > 0);
    try testing.expectEqual(line.line_height, line.height);
    try testing.expect(line.line_height >= line.ascent + line.descent - 0.001);

    const empty = engine.measure("", 16, 1);
    try testing.expectEqual(@as(f32, 0), empty.width);
    try testing.expectApproxEqAbs(line.line_height, empty.line_height, 0.001);
    try testing.expectApproxEqAbs(line.ascent, empty.ascent, 0.001);

    // Font advances scale linearly with logical size and logical metrics are
    // stable across device scales.
    const small = engine.measure("Ziv", 16, 1);
    const large = engine.measure("Ziv", 32, 1);
    try testing.expect(small.width > 0);
    try testing.expect(large.width > small.width * 1.9);
    try testing.expect(large.width < small.width * 2.1);
    try testing.expect(large.ascent > small.ascent * 1.9);
    try testing.expect(large.ascent < small.ascent * 2.1);

    const mixed = engine.measure("Ziv 字体", 16, 1);
    const cjk = engine.measure("中文", 16, 1);
    try testing.expect(cjk.width > 24);
    try testing.expect(mixed.width > cjk.width);
    const mixed_at_2 = engine.measure("Ziv 字体", 16, 2);
    // The system font uses optical sizing/tracking, so logical width can shift
    // slightly with physical size; it must still describe roughly the same
    // logical text instead of being scaled or left in physical pixels.
    try testing.expect(mixed_at_2.width > mixed.width * 0.85);
    try testing.expect(mixed_at_2.width < mixed.width * 1.15);
    try testing.expect(mixed_at_2.line_height > mixed.line_height * 0.85);
    try testing.expect(mixed_at_2.line_height < mixed.line_height * 1.15);

    // Moving the wrapper preserves the native handle used by borrowed engines.
    var moved = core;
    core = .{};
    const moved_engine = moved.font();
    try testing.expectEqual(@intFromPtr(engine.context), @intFromPtr(moved_engine.context));
    try testing.expect(moved_engine.measure("Ziv 中文", 18, 1).width > 0);

    // The moved-from wrapper is now a safe no-op engine.
    const inactive = core.font();
    try testing.expectEqual(@as(f32, 0), inactive.measure("Ziv", 16, 1).width);
    try testing.expectEqual(@as(f32, 0), inactive.lineMetrics(16, 1).height);

    moved.deinit();
    moved.deinit();
    core.deinit();
    try testing.expect(moved.handle == null);
}

test "coretext draws English and CJK inside clip and leaves outside and padding untouched" {
    var core = try Engine.init();
    defer core.deinit();
    const engine = core.font();

    const width = 180;
    const height = 64;
    const stride = width * software.bytes_per_pixel + 16;
    var pixels: [height * stride]u8 = @splat(0xAA);
    const surface = try font_mod.Surface.init(pixels[0..], width, height, stride);
    const background = font_mod.Color.init(20, 40, 60, 255);
    fillSurface(surface, background);

    const clip = font_mod.Rect{ .x = 6, .y = 6, .width = 120, .height = 40 };
    engine.draw(surface, "Ziv 中文", 6, 6, .{
        .size = 22,
        .scale = 1,
        .color = font_mod.Color.white,
        .clip = clip,
    });

    var painted_inside: usize = 0;
    var painted_outside: usize = 0;
    for (0..height) |y| {
        for (0..width) |x| {
            const changed = !pixelEquals(surface, x, y, background);
            const inside_clip = x >= 6 and x < 126 and y >= 6 and y < 46;
            if (changed) {
                if (inside_clip) {
                    painted_inside += 1;
                } else {
                    painted_outside += 1;
                }
            }
        }
        for (width * software.bytes_per_pixel..stride) |pad| {
            try testing.expectEqual(@as(u8, 0xAA), pixels[y * stride + pad]);
        }
    }
    try testing.expect(painted_inside > 100);
    try testing.expectEqual(@as(usize, 0), painted_outside);

    // CJK characters render through fallback even without surrounding Latin.
    var cjk_pixels: [64 * 48 * software.bytes_per_pixel]u8 = @splat(0);
    const cjk_surface = try font_mod.Surface.init(cjk_pixels[0..], 64, 48, 64 * software.bytes_per_pixel);
    fillSurface(cjk_surface, font_mod.Color.black);
    engine.draw(cjk_surface, "中文", 4, 4, .{
        .size = 24,
        .scale = 1,
        .color = font_mod.Color.white,
    });
    var cjk_painted: usize = 0;
    for (0..48) |y| {
        for (0..64) |x| {
            if (!pixelEquals(cjk_surface, x, y, font_mod.Color.black)) cjk_painted += 1;
        }
    }
    try testing.expect(cjk_painted > 40);

    // Opaque text on an opaque background keeps destination alpha opaque.
    for (0..48) |y| {
        for (0..64) |x| {
            try testing.expectEqual(@as(u8, 255), cjk_surface.getPixel(x, y)[3]);
        }
    }
}

test "coretext draw scales with device scale and clips at surface edges" {
    var core = try Engine.init();
    defer core.deinit();
    const engine = core.font();

    const width = 400;
    const height = 160;
    const stride = width * software.bytes_per_pixel;

    var pixels_1x: [height * stride]u8 = @splat(0);
    var pixels_2x: [height * stride]u8 = @splat(0);
    const surface_1x = try font_mod.Surface.init(pixels_1x[0..], width, height, stride);
    const surface_2x = try font_mod.Surface.init(pixels_2x[0..], width, height, stride);
    fillSurface(surface_1x, font_mod.Color.black);
    fillSurface(surface_2x, font_mod.Color.black);

    engine.draw(surface_1x, "Ziv 中文", 10, 10, .{
        .size = 20,
        .scale = 1,
        .color = font_mod.Color.white,
    });
    engine.draw(surface_2x, "Ziv 中文", 20, 20, .{
        .size = 20,
        .scale = 2,
        .color = font_mod.Color.white,
    });

    const Bounds = struct {
        count: usize = 0,
        min_x: usize = std.math.maxInt(usize),
        max_x: usize = 0,
        min_y: usize = std.math.maxInt(usize),
        max_y: usize = 0,
    };
    var bounds_1x: Bounds = .{};
    var bounds_2x: Bounds = .{};
    for (0..height) |y| {
        for (0..width) |x| {
            if (!pixelEquals(surface_1x, x, y, font_mod.Color.black)) {
                bounds_1x.count += 1;
                bounds_1x.min_x = @min(bounds_1x.min_x, x);
                bounds_1x.max_x = @max(bounds_1x.max_x, x);
                bounds_1x.min_y = @min(bounds_1x.min_y, y);
                bounds_1x.max_y = @max(bounds_1x.max_y, y);
            }
            if (!pixelEquals(surface_2x, x, y, font_mod.Color.black)) {
                bounds_2x.count += 1;
                bounds_2x.min_x = @min(bounds_2x.min_x, x);
                bounds_2x.max_x = @max(bounds_2x.max_x, x);
                bounds_2x.min_y = @min(bounds_2x.min_y, y);
                bounds_2x.max_y = @max(bounds_2x.max_y, y);
            }
        }
    }
    try testing.expect(bounds_1x.count > 50);
    try testing.expect(bounds_2x.count > bounds_1x.count * 2);
    const span_1x = bounds_1x.max_x - bounds_1x.min_x + 1;
    const span_2x = bounds_2x.max_x - bounds_2x.min_x + 1;
    try testing.expect(span_2x > span_1x * 3 / 2);
    try testing.expect(bounds_2x.min_y > 0 and bounds_2x.max_y < height);

    // Negative origins clip at the top-left edge without wrapping or writing out
    // of bounds; text straddling the bottom-right edge clips there too.
    var edge_pixels: [48 * 64 * software.bytes_per_pixel]u8 = @splat(0x55);
    const edge_surface = try font_mod.Surface.init(edge_pixels[0..], 64, 48, 64 * software.bytes_per_pixel);
    fillSurface(edge_surface, font_mod.Color.rgb(10, 20, 30));
    engine.draw(edge_surface, "Ziv 中文", -18, -12, .{
        .size = 28,
        .scale = 1,
        .color = font_mod.Color.white,
    });
    engine.draw(edge_surface, "Ziv 中文", 52, 40, .{
        .size = 28,
        .scale = 1,
        .color = font_mod.Color.white,
    });
    var edge_painted: usize = 0;
    for (0..48) |y| {
        for (0..64) |x| {
            if (edge_surface.getPixel(x, y)[3] != 255) return error.TestUnexpectedResult;
            if (!pixelEquals(edge_surface, x, y, font_mod.Color.rgb(10, 20, 30))) edge_painted += 1;
        }
    }
    try testing.expect(edge_painted > 10);

    // The reusable scratch buffer handles shrink and subsequent growth.
    var small_pixels: [32 * 32 * software.bytes_per_pixel]u8 = @splat(0);
    const small_surface = try font_mod.Surface.init(small_pixels[0..], 32, 32, 32 * software.bytes_per_pixel);
    fillSurface(small_surface, font_mod.Color.black);
    engine.draw(small_surface, "Ziv", 2, 2, .{ .size = 12, .scale = 1, .color = font_mod.Color.white });
    var small_count: usize = 0;
    for (0..32) |y| {
        for (0..32) |x| {
            if (!pixelEquals(small_surface, x, y, font_mod.Color.black)) small_count += 1;
        }
    }
    try testing.expect(small_count > 10);
}

test "coretext renders upright glyphs with a top-left origin and scaled logical clip" {
    var core = try Engine.init();
    defer core.deinit();
    const engine = core.font();

    const width = 64;
    const height = 64;
    const stride = width * software.bytes_per_pixel;
    var pixels: [height * stride]u8 = @splat(0);
    const surface = try font_mod.Surface.init(pixels[0..], width, height, stride);
    fillSurface(surface, font_mod.Color.black);

    const line = engine.lineMetrics(32, 1);
    engine.draw(surface, "L", 4, 4, .{
        .size = 32,
        .scale = 1,
        .color = font_mod.Color.white,
    });

    var min_x: usize = width;
    var max_x: usize = 0;
    var min_y: usize = height;
    var max_y: usize = 0;
    var total: usize = 0;
    for (0..height) |y| {
        for (0..width) |x| {
            if (!pixelEquals(surface, x, y, font_mod.Color.black)) {
                total += 1;
                min_x = @min(min_x, x);
                max_x = @max(max_x, x);
                min_y = @min(min_y, y);
                max_y = @max(max_y, y);
            }
        }
    }
    try testing.expect(total > 30);
    try testing.expect(min_x >= 4);
    try testing.expect(min_y >= 4);
    try testing.expect(max_y < 4 + @as(usize, @intFromFloat(@ceil(line.line_height))) + 2);

    // In an upright "L" the horizontal foot sits at the bottom of the glyph
    // box; a vertically flipped bitmap would put the heavy bar at the top.
    const glyph_height = max_y - min_y + 1;
    const quarter = @max(glyph_height / 4, 1);
    var top_count: usize = 0;
    var bottom_count: usize = 0;
    for (min_y..max_y + 1) |y| {
        for (min_x..max_x + 1) |x| {
            if (pixelEquals(surface, x, y, font_mod.Color.black)) continue;
            if (y < min_y + quarter) top_count += 1;
            if (y + quarter > max_y) bottom_count += 1;
        }
    }
    try testing.expect(bottom_count > top_count);

    // Logical clips scale with the device scale.
    const clip_width = 120;
    const clip_height = 80;
    const clip_stride = clip_width * software.bytes_per_pixel;
    var clip_pixels: [clip_height * clip_stride]u8 = @splat(0);
    const clip_surface = try font_mod.Surface.init(clip_pixels[0..], clip_width, clip_height, clip_stride);
    fillSurface(clip_surface, font_mod.Color.black);
    engine.draw(clip_surface, "Ziv 中文", 10, 10, .{
        .size = 20,
        .scale = 2,
        .color = font_mod.Color.white,
        .clip = .{ .x = 20, .y = 20, .width = 50, .height = 24 },
    });
    var clip_painted: usize = 0;
    for (0..clip_height) |y| {
        for (0..clip_width) |x| {
            const changed = !pixelEquals(clip_surface, x, y, font_mod.Color.black);
            const in_physical_clip = x >= 40 and x < 140 and y >= 40 and y < 88;
            if (changed) {
                try testing.expect(in_physical_clip);
                clip_painted += 1;
            }
        }
    }
    try testing.expect(clip_painted > 50);
}

test "coretext handles empty, invalid, transparent and malformed inputs safely" {
    var core = try Engine.init();
    defer core.deinit();
    const engine = core.font();

    const width = 96;
    const height = 48;
    const stride = width * software.bytes_per_pixel;
    var pixels: [height * stride]u8 = @splat(0);
    const surface = try font_mod.Surface.init(pixels[0..], width, height, stride);
    const background = font_mod.Color.rgb(15, 25, 35);
    fillSurface(surface, background);
    var reference: [height * stride]u8 = undefined;
    @memcpy(reference[0..], pixels[0..]);

    // Invalid sizes, transparent color, malformed UTF-8 and clips that miss the
    // surface or are degenerate draw nothing.
    engine.draw(surface, "", 4, 4, .{ .size = 16, .color = font_mod.Color.white });
    engine.draw(surface, "abc", 4, 4, .{ .size = 0, .color = font_mod.Color.white });
    engine.draw(surface, "abc", 4, 4, .{ .size = -3, .color = font_mod.Color.white });
    engine.draw(surface, "abc", 4, 4, .{ .size = std.math.nan(f32), .color = font_mod.Color.white });
    engine.draw(surface, "abc", 4, 4, .{ .size = 16, .color = font_mod.Color.white.withAlpha(0) });
    engine.draw(surface, "\xFF\xFE", 4, 4, .{ .size = 16, .color = font_mod.Color.white });
    engine.draw(surface, "abc", 4, 4, .{
        .size = 16,
        .color = font_mod.Color.white,
        .clip = .{ .x = 200, .y = 0, .width = 10, .height = 10 },
    });
    engine.draw(surface, "abc", 4, 4, .{
        .size = 16,
        .color = font_mod.Color.white,
        .clip = .{ .x = 0, .y = 0, .width = 0, .height = 10 },
    });
    engine.draw(surface, "abc", 4, 4, .{
        .size = 16,
        .color = font_mod.Color.white,
        .clip = .{ .x = 0, .y = 0, .width = std.math.nan(f32), .height = 10 },
    });
    engine.draw(surface, "abc", std.math.nan(f32), 4, .{ .size = 16, .color = font_mod.Color.white });
    engine.draw(surface, "abc", 1.0e30, 1.0e30, .{ .size = 16, .color = font_mod.Color.white });
    try testing.expectEqualSlices(u8, reference[0..], pixels[0..]);

    // Malformed UTF-8 measures zero width while retaining line metrics.
    const invalid_metrics = engine.measure("\xFF\xFE", 16, 1);
    try testing.expectEqual(@as(f32, 0), invalid_metrics.width);
    try testing.expect(invalid_metrics.line_height > 0);

    // Invalid sizes and scales follow the font.Engine contract.
    try testing.expectEqual(@as(f32, 0), engine.measure("abc", 0, 1).width);
    try testing.expectEqual(@as(f32, 0), engine.measure("abc", std.math.nan(f32), 1).width);
    try testing.expectEqual(@as(f32, 0), engine.lineMetrics(-1, 1).height);

    // Invalid scale is normalized to 1 rather than failing or looping.
    fillSurface(surface, background);
    engine.draw(surface, "A", 4, 4, .{ .size = 16, .scale = 0, .color = font_mod.Color.white });
    var painted: usize = 0;
    for (0..height) |y| {
        for (0..width) |x| {
            if (!pixelEquals(surface, x, y, background)) painted += 1;
        }
    }
    try testing.expect(painted > 0);

    // Empty surfaces and uninitialized engines are safe no-ops.
    var empty_pixels: [0]u8 = .{};
    const empty_surface = try font_mod.Surface.init(empty_pixels[0..], 0, 0, 0);
    engine.draw(empty_surface, "Ziv", 0, 0, .{ .size = 16, .color = font_mod.Color.white });

    var inactive = Engine{};
    const inactive_engine = inactive.font();
    try testing.expectEqual(@as(f32, 0), inactive_engine.measure("abc", 16, 1).width);
    try testing.expectEqual(@as(f32, 0), inactive_engine.lineMetrics(16, 1).height);
    fillSurface(surface, background);
    @memcpy(reference[0..], pixels[0..]);
    inactive_engine.draw(surface, "abc", 4, 4, .{ .size = 16, .color = font_mod.Color.white });
    try testing.expectEqualSlices(u8, reference[0..], pixels[0..]);
    inactive.deinit();
    inactive.deinit();
}

test "coretext straight alpha blending composites over opaque backgrounds" {
    var core = try Engine.init();
    defer core.deinit();
    const engine = core.font();

    const width = 64;
    const height = 40;
    const stride = width * software.bytes_per_pixel;
    const background = font_mod.Color.rgb(40, 80, 120);
    const foreground = font_mod.Color.init(255, 255, 255, 160);
    var opaque_pixels: [height * stride]u8 = @splat(0);
    var blend_pixels: [height * stride]u8 = @splat(0);
    const opaque_surface = try font_mod.Surface.init(opaque_pixels[0..], width, height, stride);
    const blend_surface = try font_mod.Surface.init(blend_pixels[0..], width, height, stride);
    fillSurface(opaque_surface, background);
    fillSurface(blend_surface, background);

    engine.draw(opaque_surface, "Ziv", 4, 4, .{
        .size = 24,
        .scale = 1,
        .color = font_mod.Color.white,
    });
    engine.draw(blend_surface, "Ziv", 4, 4, .{
        .size = 24,
        .scale = 1,
        .color = foreground,
    });

    var changed_opaque: usize = 0;
    var changed_blend: usize = 0;
    var blended_mid: usize = 0;
    for (0..height) |y| {
        for (0..width) |x| {
            const opaque_px = opaque_surface.getPixel(x, y);
            const blend_px = blend_surface.getPixel(x, y);
            if (opaque_px[0] != background.r or opaque_px[1] != background.g or opaque_px[2] != background.b) {
                changed_opaque += 1;
            }
            if (blend_px[0] != background.r or blend_px[1] != background.g or blend_px[2] != background.b) {
                changed_blend += 1;
                // A translucent white over the background stays between the
                // background and foreground channels rather than jumping past.
                if (blend_px[0] >= background.r and blend_px[0] <= 255 and
                    blend_px[1] >= background.g and blend_px[1] <= 255 and
                    blend_px[2] >= background.b and blend_px[2] <= 255 and
                    blend_px[0] > background.r and blend_px[0] < 255)
                {
                    blended_mid += 1;
                }
            }
            try testing.expectEqual(@as(u8, 255), opaque_px[3]);
            try testing.expectEqual(@as(u8, 255), blend_px[3]);
        }
    }
    try testing.expect(changed_opaque > 20);
    try testing.expect(changed_blend > 20);
    try testing.expect(blended_mid > 0);
}
