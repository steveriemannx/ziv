//! Deterministic headless software rasterizer for `paint.Command` lists.
//!
//! The target is a caller-owned RGBA8888 byte buffer (`r`, `g`, `b`, `a` in
//! memory order, 4 bytes per pixel) with a row-major, top-left origin and
//! x growing right, y growing down. `stride` is the row pitch in bytes and must
//! be at least `width * 4`; padding bytes beyond the pixel region are never
//! read or written.
//!
//! Coordinates are logical pixels. A pixel is covered when its center
//! `(x + 0.5, y + 0.5)` lies inside the half-open shape rectangle. This gives
//! exact, stable results for integer-aligned rectangles without anti-aliasing.
//! Rectangles with non-finite coordinates or non-positive size are ignored.
//! Shapes are clipped against the target bounds and the active clip; geometry
//! entirely outside either produces no writes.
//!
//! Colors and destination pixels are straight (non-premultiplied) alpha.
//! `blendOver` performs source-over compositing with deterministic integer
//! rounding. `clear` writes the requested RGBA bytes directly, including alpha,
//! and ignores the active clip.
//!
//! Rendering performs no allocation. The renderer borrows the pixel buffer and
//! an optional caller-provided clip stack; both must remain valid for the call
//! and, for the pixel buffer, until its contents are no longer observed.
//! Consumption is synchronous: when `render` returns, all output is committed.

const std = @import("std");
const geometry = @import("geometry.zig");
const paint = @import("paint.zig");

pub const bytes_per_pixel: usize = 4;

pub const SurfaceError = error{
    InvalidStride,
    BufferTooSmall,
    SizeOverflow,
};

/// A borrowed RGBA8888 pixel buffer.
///
/// `pixels` is not owned. Its length must cover `stride * height` bytes and
/// `stride` must be at least `width * bytes_per_pixel`. Zero width or height is
/// allowed; such a surface accepts no pixels.
pub const Surface = struct {
    pixels: []u8,
    width: usize,
    height: usize,
    stride: usize,

    pub fn init(pixels: []u8, width: usize, height: usize, stride: usize) SurfaceError!Surface {
        const row_bytes = std.math.mul(usize, width, bytes_per_pixel) catch return error.SizeOverflow;
        if (stride < row_bytes) return error.InvalidStride;
        const required = std.math.mul(usize, stride, height) catch return error.SizeOverflow;
        if (pixels.len < required) return error.BufferTooSmall;
        return .{ .pixels = pixels, .width = width, .height = height, .stride = stride };
    }

    /// Byte offset of pixel `(x, y)`. Caller must ensure `x < width` and
    /// `y < height`.
    pub fn byteOffset(self: Surface, x: usize, y: usize) usize {
        std.debug.assert(x < self.width and y < self.height);
        return y * self.stride + x * bytes_per_pixel;
    }

    /// Returns `[r, g, b, a]` for an in-bounds pixel.
    pub fn getPixel(self: Surface, x: usize, y: usize) [4]u8 {
        const offset = self.byteOffset(x, y);
        return .{
            self.pixels[offset],
            self.pixels[offset + 1],
            self.pixels[offset + 2],
            self.pixels[offset + 3],
        };
    }
};

/// One source-over blend of straight-alpha `src` over straight-alpha `dst`.
///
/// Both values are `[r, g, b, a]` in 0..255. Opaque and transparent sources
/// short-circuit; otherwise the result is:
///
///   alpha_sum = As * 255 + Ad * (255 - As)
///   out_a     = round(alpha_sum / 255)
///   out_c     = round((Cs * As * 255 + Cd * Ad * (255 - As)) / alpha_sum)
///
/// using integer arithmetic with half-denominator rounding. If the result
/// alpha is zero the pixel is written as transparent black.
pub fn blendOver(dst: [4]u8, src: paint.Color) [4]u8 {
    if (src.a == 0) return dst;
    if (src.a == 255) return .{ src.r, src.g, src.b, 255 };

    const sa: u32 = src.a;
    const da: u32 = dst[3];
    const inv_sa: u32 = 255 - sa;
    const alpha_sum: u32 = sa * 255 + da * inv_sa;
    if (alpha_sum == 0) return .{ 0, 0, 0, 0 };

    const out_a: u8 = @intCast((alpha_sum + 127) / 255);
    return .{
        blendChannel(src.r, dst[0], sa, da, inv_sa, alpha_sum),
        blendChannel(src.g, dst[1], sa, da, inv_sa, alpha_sum),
        blendChannel(src.b, dst[2], sa, da, inv_sa, alpha_sum),
        out_a,
    };
}

fn blendChannel(s: u8, d: u8, sa: u32, da: u32, inv_sa: u32, denominator: u32) u8 {
    const numerator: u64 = @as(u64, s) * sa * 255 + @as(u64, d) * da * inv_sa;
    return @intCast((numerator + denominator / 2) / denominator);
}

pub const RenderError = error{
    /// A `push_clip` needed more entries than `clip_scratch` provides.
    ClipStackOverflow,
    /// A `pop_clip` had no matching push, or pushes were left open at the end.
    UnbalancedClip,
};

/// Renders painter-ordered commands into `surface`.
///
/// The renderer borrows `surface` and `clip_scratch`. `render` starts with an
/// unbounded clip and pushes/pops using `clip_scratch`; the scratch depth limits
/// nested clipping. If `render` returns an error, commands already processed
/// remain in the surface and the caller may retry with a larger scratch stack
/// or corrected command list. The renderer itself allocates nothing and can be
/// reused for any number of frames.
pub const Renderer = struct {
    surface: Surface,
    clip_scratch: []paint.Clip = &.{},

    pub fn init(surface: Surface, clip_scratch: []paint.Clip) Renderer {
        return .{ .surface = surface, .clip_scratch = clip_scratch };
    }

    /// Processes commands in order. Clip state is local to the call and starts
    /// unbounded. Returns `error.UnbalancedClip` if a pop has no matching push
    /// or if a push is still open when the stream ends.
    pub fn render(self: *Renderer, commands: []const paint.Command) RenderError!void {
        var clip: paint.Clip = .unbounded;
        var depth: usize = 0;

        for (commands) |command| {
            switch (command) {
                .clear => |color| self.clear(color),
                .fill_rect => |fill| self.fillRectClipped(fill.rect, fill.color, clip),
                .stroke_rect => |stroke| self.strokeRectClipped(stroke.rect, stroke.color, stroke.width, clip),
                .push_clip => |rect| {
                    if (depth == self.clip_scratch.len) return error.ClipStackOverflow;
                    self.clip_scratch[depth] = clip;
                    depth += 1;
                    clip = clip.intersect(rect);
                },
                .pop_clip => {
                    if (depth == 0) return error.UnbalancedClip;
                    depth -= 1;
                    clip = self.clip_scratch[depth];
                },
            }
        }
        if (depth != 0) return error.UnbalancedClip;
    }

    /// Replaces every pixel in the surface with `color` (alpha included),
    /// ignoring the clip and leaving stride padding untouched.
    pub fn clear(self: *Renderer, color: paint.Color) void {
        const surface = self.surface;
        if (surface.width == 0 or surface.height == 0) return;
        const bytes = [4]u8{ color.r, color.g, color.b, color.a };
        for (0..surface.height) |y| {
            var offset = y * surface.stride;
            for (0..surface.width) |_| {
                surface.pixels[offset] = bytes[0];
                surface.pixels[offset + 1] = bytes[1];
                surface.pixels[offset + 2] = bytes[2];
                surface.pixels[offset + 3] = bytes[3];
                offset += bytes_per_pixel;
            }
        }
    }

    /// Fills `rect` with no clip beyond the surface bounds.
    pub fn fillRect(self: *Renderer, rect: geometry.Rect, color: paint.Color) void {
        self.fillRectClipped(rect, color, .unbounded);
    }

    /// Draws a border of `width` inside `rect` with no clip beyond the surface
    /// bounds. The border bands do not overlap.
    pub fn strokeRect(
        self: *Renderer,
        rect: geometry.Rect,
        color: paint.Color,
        width: f32,
    ) void {
        self.strokeRectClipped(rect, color, width, .unbounded);
    }

    fn fillRectClipped(
        self: *Renderer,
        rect: geometry.Rect,
        color: paint.Color,
        clip: paint.Clip,
    ) void {
        if (color.a == 0) return;
        const visible = self.clipBox(rect, clip) orelse return;
        self.fillBox(visible, color);
    }

    fn strokeRectClipped(
        self: *Renderer,
        rect: geometry.Rect,
        color: paint.Color,
        width: f32,
        clip: paint.Clip,
    ) void {
        if (color.a == 0) return;
        if (!paint.isDrawableRect(rect)) return;
        if (!std.math.isFinite(width) or !(width > 0)) return;

        const inner = rect.inset(geometry.Edges.all(width));
        if (inner.isEmpty()) {
            self.fillRectClipped(rect, color, clip);
            return;
        }

        // The inner rectangle has positive extents, so the four bands below
        // are non-overlapping and each lies inside the outer rectangle.
        const middle_height = inner.height;
        self.fillRectClipped(.{
            .x = rect.x,
            .y = rect.y,
            .width = rect.width,
            .height = width,
        }, color, clip);
        self.fillRectClipped(.{
            .x = rect.x,
            .y = inner.bottom(),
            .width = rect.width,
            .height = width,
        }, color, clip);
        self.fillRectClipped(.{
            .x = rect.x,
            .y = inner.y,
            .width = width,
            .height = middle_height,
        }, color, clip);
        self.fillRectClipped(.{
            .x = inner.right(),
            .y = inner.y,
            .width = width,
            .height = middle_height,
        }, color, clip);
    }

    fn clipBox(
        self: *const Renderer,
        rect: geometry.Rect,
        clip: paint.Clip,
    ) ?PixelBox {
        const box = rectPixelBox(rect, self.surface) orelse return null;
        switch (clip) {
            .empty => return null,
            .unbounded => return box,
            .rect => |clip_rect| {
                const clip_pixel_box = rectPixelBox(clip_rect, self.surface) orelse return null;
                const visible: PixelBox = .{
                    .x0 = @max(box.x0, clip_pixel_box.x0),
                    .x1 = @min(box.x1, clip_pixel_box.x1),
                    .y0 = @max(box.y0, clip_pixel_box.y0),
                    .y1 = @min(box.y1, clip_pixel_box.y1),
                };
                if (visible.x0 >= visible.x1 or visible.y0 >= visible.y1) return null;
                return visible;
            },
        }
    }

    fn fillBox(self: *Renderer, box: PixelBox, color: paint.Color) void {
        const surface = self.surface;
        const row_pixels = box.x1 - box.x0;
        const src = [4]u8{ color.r, color.g, color.b, color.a };
        for (box.y0..box.y1) |y| {
            var offset = y * surface.stride + box.x0 * bytes_per_pixel;
            if (color.a == 255) {
                for (0..row_pixels) |_| {
                    surface.pixels[offset] = src[0];
                    surface.pixels[offset + 1] = src[1];
                    surface.pixels[offset + 2] = src[2];
                    surface.pixels[offset + 3] = src[3];
                    offset += bytes_per_pixel;
                }
            } else {
                for (0..row_pixels) |_| {
                    const dst = [4]u8{
                        surface.pixels[offset],
                        surface.pixels[offset + 1],
                        surface.pixels[offset + 2],
                        surface.pixels[offset + 3],
                    };
                    const blended = blendOver(dst, color);
                    surface.pixels[offset] = blended[0];
                    surface.pixels[offset + 1] = blended[1];
                    surface.pixels[offset + 2] = blended[2];
                    surface.pixels[offset + 3] = blended[3];
                    offset += bytes_per_pixel;
                }
            }
        }
    }
};

const Span = struct {
    start: usize,
    end: usize,
};

const PixelBox = struct {
    x0: usize,
    x1: usize,
    y0: usize,
    y1: usize,
};

fn axisSpan(origin: f32, extent: f32, limit: usize) ?Span {
    if (!std.math.isFinite(origin) or !std.math.isFinite(extent)) return null;
    if (!(extent > 0)) return null;

    // Compute in f64 so large finite f32 rectangles cannot overflow before
    // being clamped to the surface bounds.
    const first_edge: f64 = @floatCast(origin);
    const last_edge: f64 = first_edge + @as(f64, @floatCast(extent));
    const limit_f: f64 = @floatFromInt(limit);

    // Pixel centers are at x + 0.5, so the covered integer range is
    // [ceil(origin - 0.5), ceil(end - 0.5)) intersect [0, limit).
    const first_f = @max(@ceil(first_edge - 0.5), 0.0);
    const last_f = @min(@ceil(last_edge - 0.5), limit_f);
    if (!(last_f > first_f)) return null;

    const start: usize = @intFromFloat(first_f);
    const end: usize = @min(@as(usize, @intFromFloat(last_f)), limit);
    if (start >= end) return null;
    return .{ .start = start, .end = end };
}

fn rectPixelBox(rect: geometry.Rect, surface: Surface) ?PixelBox {
    if (!paint.isDrawableRect(rect)) return null;
    const xs = axisSpan(rect.x, rect.width, surface.width) orelse return null;
    const ys = axisSpan(rect.y, rect.height, surface.height) orelse return null;
    return .{ .x0 = xs.start, .x1 = xs.end, .y0 = ys.start, .y1 = ys.end };
}

const testing = std.testing;
const Color = paint.Color;

fn pixelAt(surface: Surface, x: usize, y: usize) Color {
    const bytes = surface.getPixel(x, y);
    return Color.init(bytes[0], bytes[1], bytes[2], bytes[3]);
}

test "surface validation rejects invalid stride and short buffers" {
    var pixels: [16]u8 = undefined;
    const surface = try Surface.init(pixels[0..], 2, 2, 8);
    try testing.expectEqual(@as(usize, 8), surface.byteOffset(0, 1));
    try testing.expectEqual(@as(usize, 12), surface.byteOffset(1, 1));

    try testing.expectError(error.InvalidStride, Surface.init(pixels[0..], 2, 2, 7));
    try testing.expectError(error.BufferTooSmall, Surface.init(pixels[0..15], 2, 2, 8));
    try testing.expectError(error.SizeOverflow, Surface.init(pixels[0..], std.math.maxInt(usize), 1, 0));
}

test "clear and fill write exact RGBA and leave stride padding untouched" {
    var pixels: [3 * 16]u8 = undefined;
    @memset(&pixels, 0xAA);
    const surface = try Surface.init(pixels[0..], 3, 3, 16);
    var renderer = Renderer.init(surface, &.{});

    renderer.clear(Color.init(1, 2, 3, 4));
    for (0..3) |y| {
        for (0..3) |x| {
            try testing.expect(pixelAt(surface, x, y).eql(Color.init(1, 2, 3, 4)));
        }
        for (12..16) |padding| {
            try testing.expectEqual(@as(u8, 0xAA), pixels[y * 16 + padding]);
        }
    }

    renderer.fillRect(.{ .x = 1, .y = 1, .width = 2, .height = 2 }, Color.rgb(10, 20, 30));
    try testing.expect(pixelAt(surface, 0, 0).eql(Color.init(1, 2, 3, 4)));
    try testing.expect(pixelAt(surface, 1, 0).eql(Color.init(1, 2, 3, 4)));
    try testing.expect(pixelAt(surface, 1, 1).eql(Color.rgb(10, 20, 30)));
    try testing.expect(pixelAt(surface, 2, 1).eql(Color.rgb(10, 20, 30)));
    try testing.expect(pixelAt(surface, 1, 2).eql(Color.rgb(10, 20, 30)));
    try testing.expect(pixelAt(surface, 2, 2).eql(Color.rgb(10, 20, 30)));
    for (0..3) |y| {
        for (12..16) |padding| {
            try testing.expectEqual(@as(u8, 0xAA), pixels[y * 16 + padding]);
        }
    }
}

test "command order, overlap and nested clipping follow painter order" {
    var pixels: [4 * 4 * 4]u8 = undefined;
    const surface = try Surface.init(pixels[0..], 4, 4, 16);
    var clip_storage: [4]paint.Clip = undefined;
    var renderer = Renderer.init(surface, clip_storage[0..]);

    const commands = [_]paint.Command{
        .{ .clear = Color.black },
        .{ .fill_rect = .{ .rect = .{ .x = 0, .y = 0, .width = 4, .height = 4 }, .color = Color.rgb(255, 0, 0) } },
        .{ .push_clip = .{ .x = 1, .y = 1, .width = 2, .height = 2 } },
        .{ .fill_rect = .{ .rect = .{ .x = 0, .y = 0, .width = 4, .height = 4 }, .color = Color.rgb(0, 0, 255) } },
        .{ .push_clip = .{ .x = 2, .y = 2, .width = 1, .height = 1 } },
        .{ .fill_rect = .{ .rect = .{ .x = 0, .y = 0, .width = 4, .height = 4 }, .color = Color.rgb(0, 255, 0) } },
        .pop_clip,
        .{ .fill_rect = .{ .rect = .{ .x = 1, .y = 1, .width = 1, .height = 1 }, .color = Color.rgb(255, 255, 0) } },
        .pop_clip,
        .{ .fill_rect = .{ .rect = .{ .x = 3, .y = 3, .width = 1, .height = 1 }, .color = Color.white } },
    };
    try renderer.render(&commands);

    try testing.expect(pixelAt(surface, 0, 0).eql(Color.rgb(255, 0, 0)));
    try testing.expect(pixelAt(surface, 3, 0).eql(Color.rgb(255, 0, 0)));
    try testing.expect(pixelAt(surface, 1, 1).eql(Color.rgb(255, 255, 0)));
    try testing.expect(pixelAt(surface, 2, 1).eql(Color.rgb(0, 0, 255)));
    try testing.expect(pixelAt(surface, 1, 2).eql(Color.rgb(0, 0, 255)));
    try testing.expect(pixelAt(surface, 2, 2).eql(Color.rgb(0, 255, 0)));
    try testing.expect(pixelAt(surface, 3, 3).eql(Color.white));
}

test "straight alpha source-over blending is deterministic" {
    try testing.expectEqual([4]u8{ 127, 127, 127, 255 }, blendOver(.{ 255, 255, 255, 255 }, Color.init(0, 0, 0, 128)));
    try testing.expectEqual([4]u8{ 200, 100, 50, 128 }, blendOver(.{ 0, 0, 0, 0 }, Color.init(200, 100, 50, 128)));
    try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, blendOver(.{ 255, 0, 0, 255 }, Color.init(0, 255, 0, 0)));
    try testing.expectEqual([4]u8{ 10, 20, 30, 255 }, blendOver(.{ 1, 2, 3, 4 }, Color.init(10, 20, 30, 255)));

    var pixels: [2 * 4]u8 = undefined;
    const surface = try Surface.init(pixels[0..], 2, 1, 8);
    var renderer = Renderer.init(surface, &.{});
    renderer.clear(Color.transparent);
    renderer.fillRect(.{ .x = 0, .y = 0, .width = 2, .height = 1 }, Color.init(255, 0, 0, 128));
    renderer.fillRect(.{ .x = 1, .y = 0, .width = 1, .height = 1 }, Color.init(0, 0, 255, 128));

    try testing.expect(pixelAt(surface, 0, 0).eql(Color.init(255, 0, 0, 128)));
    try testing.expect(pixelAt(surface, 1, 0).eql(Color.init(85, 0, 170, 192)));
}

test "stroke rectangles draw inside bounds once at corners" {
    var pixels: [5 * 5 * 4]u8 = undefined;
    const surface = try Surface.init(pixels[0..], 5, 5, 20);
    var renderer = Renderer.init(surface, &.{});
    renderer.clear(Color.black);
    renderer.strokeRect(.{ .x = 0, .y = 0, .width = 5, .height = 5 }, Color.white, 1);

    for (0..5) |i| {
        try testing.expect(pixelAt(surface, i, 0).eql(Color.white));
        try testing.expect(pixelAt(surface, i, 4).eql(Color.white));
        try testing.expect(pixelAt(surface, 0, i).eql(Color.white));
        try testing.expect(pixelAt(surface, 4, i).eql(Color.white));
    }
    for (1..4) |y| {
        for (1..4) |x| {
            try testing.expect(pixelAt(surface, x, y).eql(Color.black));
        }
    }

    var translucent_pixels: [3 * 3 * 4]u8 = undefined;
    const translucent = try Surface.init(translucent_pixels[0..], 3, 3, 12);
    var translucent_renderer = Renderer.init(translucent, &.{});
    translucent_renderer.clear(Color.white);
    translucent_renderer.strokeRect(
        .{ .x = 0, .y = 0, .width = 3, .height = 3 },
        Color.init(0, 0, 0, 128),
        1,
    );
    try testing.expect(pixelAt(translucent, 0, 0).eql(Color.init(127, 127, 127, 255)));
    try testing.expect(pixelAt(translucent, 2, 2).eql(Color.init(127, 127, 127, 255)));
    try testing.expect(pixelAt(translucent, 1, 0).eql(Color.init(127, 127, 127, 255)));
    try testing.expect(pixelAt(translucent, 1, 1).eql(Color.white));

    translucent_renderer.clear(Color.white);
    translucent_renderer.strokeRect(
        .{ .x = 0, .y = 0, .width = 3, .height = 3 },
        Color.init(0, 0, 0, 128),
        3,
    );
    for (0..3) |y| {
        for (0..3) |x| {
            try testing.expect(pixelAt(translucent, x, y).eql(Color.init(127, 127, 127, 255)));
        }
    }
}

test "empty clips, degenerate shapes and out-of-bounds geometry are stable" {
    var pixels: [4 * 4 * 4]u8 = undefined;
    const surface = try Surface.init(pixels[0..], 4, 4, 16);
    var clip_storage: [4]paint.Clip = undefined;
    var renderer = Renderer.init(surface, clip_storage[0..]);
    renderer.clear(Color.black);

    const commands = [_]paint.Command{
        .{ .push_clip = .{ .x = 10, .y = 10, .width = 2, .height = 2 } },
        .{ .fill_rect = .{ .rect = .{ .x = 0, .y = 0, .width = 4, .height = 4 }, .color = Color.white } },
        .{ .push_clip = .{ .x = 0, .y = 0, .width = 4, .height = 4 } },
        .{ .fill_rect = .{ .rect = .{ .x = 0, .y = 0, .width = 4, .height = 4 }, .color = Color.white } },
        .pop_clip,
        .pop_clip,
        .{ .push_clip = .{ .x = 1, .y = 1, .width = 0, .height = 2 } },
        .{ .fill_rect = .{ .rect = .{ .x = 0, .y = 0, .width = 4, .height = 4 }, .color = Color.white } },
        .pop_clip,
        .{ .fill_rect = .{ .rect = .{ .x = 0, .y = 0, .width = 0, .height = 4 }, .color = Color.white } },
        .{ .fill_rect = .{ .rect = .{ .x = 0, .y = 0, .width = -2, .height = 4 }, .color = Color.white } },
        .{ .fill_rect = .{ .rect = .{ .x = std.math.nan(f32), .y = 0, .width = 4, .height = 4 }, .color = Color.white } },
        .{ .fill_rect = .{ .rect = .{ .x = 0, .y = 0, .width = std.math.inf(f32), .height = 4 }, .color = Color.white } },
        .{ .fill_rect = .{ .rect = .{ .x = 100, .y = 100, .width = 4, .height = 4 }, .color = Color.white } },
    };
    try renderer.render(&commands);

    for (0..4) |y| {
        for (0..4) |x| {
            try testing.expect(pixelAt(surface, x, y).eql(Color.black));
        }
    }

    // Negative origins and huge finite rectangles clamp to the surface.
    const clamped = [_]paint.Command{
        .{ .fill_rect = .{ .rect = .{ .x = -2, .y = -2, .width = 4, .height = 4 }, .color = Color.rgb(255, 0, 0) } },
        .{ .fill_rect = .{ .rect = .{ .x = -1.0e30, .y = -1.0e30, .width = 2.0e30, .height = 2.0e30 }, .color = Color.rgb(0, 255, 0) } },
    };
    renderer.clear(Color.black);
    try renderer.render(&clamped);
    for (0..4) |y| {
        for (0..4) |x| {
            try testing.expect(pixelAt(surface, x, y).eql(Color.rgb(0, 255, 0)));
        }
    }

    renderer.clear(Color.black);
    renderer.fillRect(.{ .x = -2, .y = -2, .width = 4, .height = 4 }, Color.rgb(255, 0, 0));
    for (0..4) |y| {
        for (0..4) |x| {
            const expected = x < 2 and y < 2;
            try testing.expect(pixelAt(surface, x, y).eql(if (expected) Color.rgb(255, 0, 0) else Color.black));
        }
    }
}

test "clip scratch depth and unbalanced clip commands report errors" {
    var pixels: [2 * 2 * 4]u8 = undefined;
    const surface = try Surface.init(pixels[0..], 2, 2, 8);
    var scratch: [1]paint.Clip = undefined;
    var renderer = Renderer.init(surface, scratch[0..]);

    const deep = [_]paint.Command{
        .{ .clear = Color.black },
        .{ .fill_rect = .{ .rect = .{ .x = 0, .y = 0, .width = 2, .height = 2 }, .color = Color.rgb(255, 0, 0) } },
        .{ .push_clip = .{ .x = 0, .y = 0, .width = 2, .height = 2 } },
        .{ .push_clip = .{ .x = 0, .y = 0, .width = 2, .height = 2 } },
    };
    try testing.expectError(error.ClipStackOverflow, renderer.render(&deep));
    try testing.expect(pixelAt(surface, 0, 0).eql(Color.rgb(255, 0, 0)));

    const stray_pop = [_]paint.Command{.pop_clip};
    try testing.expectError(error.UnbalancedClip, renderer.render(&stray_pop));

    const unclosed = [_]paint.Command{
        .{ .push_clip = .{ .x = 0, .y = 0, .width = 1, .height = 1 } },
        .{ .fill_rect = .{ .rect = .{ .x = 0, .y = 0, .width = 2, .height = 2 }, .color = Color.rgb(0, 0, 255) } },
    };
    renderer.clear(Color.black);
    try testing.expectError(error.UnbalancedClip, renderer.render(&unclosed));
    try testing.expect(pixelAt(surface, 0, 0).eql(Color.rgb(0, 0, 255)));
    try testing.expect(pixelAt(surface, 1, 1).eql(Color.black));

    // A balanced frame renders normally after a failed one.
    const balanced = [_]paint.Command{
        .{ .clear = Color.black },
        .{ .push_clip = .{ .x = 0, .y = 0, .width = 1, .height = 1 } },
        .{ .fill_rect = .{ .rect = .{ .x = 0, .y = 0, .width = 2, .height = 2 }, .color = Color.rgb(0, 255, 0) } },
        .pop_clip,
    };
    try renderer.render(&balanced);
    try testing.expect(pixelAt(surface, 0, 0).eql(Color.rgb(0, 255, 0)));
    try testing.expect(pixelAt(surface, 1, 1).eql(Color.black));
}

test "repeated renders produce byte-identical buffers" {
    var first_pixels: [8 * 8 * 4]u8 = undefined;
    var second_pixels: [8 * 8 * 4]u8 = undefined;
    const first_surface = try Surface.init(first_pixels[0..], 8, 8, 32);
    const second_surface = try Surface.init(second_pixels[0..], 8, 8, 32);
    var first_clips: [1]paint.Clip = undefined;
    var second_clips: [1]paint.Clip = undefined;
    var first = Renderer.init(first_surface, first_clips[0..]);
    var second = Renderer.init(second_surface, second_clips[0..]);

    var storage: [8]paint.Command = undefined;
    var commands = paint.CommandList.initFixed(storage[0..]);
    try commands.clear(Color.init(10, 20, 30, 255));
    try commands.fillRect(.{ .x = 1.5, .y = 2.25, .width = 3.5, .height = 4.75 }, Color.init(255, 0, 0, 180));
    try commands.pushClip(.{ .x = 2, .y = 2, .width = 5, .height = 5 });
    try commands.strokeRect(.{ .x = 1, .y = 1, .width = 6, .height = 6 }, Color.init(0, 255, 0, 90), 2);
    try commands.fillRect(.{ .x = -10, .y = 6, .width = 30, .height = 3 }, Color.init(0, 0, 255, 128));
    try commands.popClip();

    try first.render(commands.slice());
    try second.render(commands.slice());
    try testing.expectEqualSlices(u8, first_pixels[0..], second_pixels[0..]);

    const snapshot = first_pixels;
    try first.render(commands.slice());
    try testing.expectEqualSlices(u8, snapshot[0..], first_pixels[0..]);
}
