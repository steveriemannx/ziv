//! Deterministic built-in 5x7 bitmap font and pixel text drawing for demos.
//!
//! The font is a fixed, compile-time table of 95 glyphs covering printable
//! ASCII (U+0020..U+007E, space through `~`). Each glyph is seven rows of five
//! pixels; within a row byte, bit 4 is the leftmost pixel and bits 3..0 follow.
//! No atlas, allocator, platform text service or mutable global state is used.
//!
//! ## Text model
//!
//! Text is a single line and is not wrapped, shaped or kerned. Input is decoded
//! as UTF-8 per code point. A well-formed code point outside printable ASCII,
//! such as a non-ASCII character or a control code, renders as the `?` fallback
//! glyph and still advances one glyph cell. Malformed UTF-8 never traps: each
//! byte that cannot start a valid sequence is treated as one fallback glyph and
//! the next byte is examined independently, so invalid input is visible and
//! deterministic. Overlong encodings, surrogate halves and values above
//! U+10FFFF are rejected as malformed.
//!
//! ## Scale
//!
//! `scale` is an integer pixel multiplier: each font pixel becomes a
//! `scale` x `scale` block. `scale == 0` produces no output: `measure` returns
//! `{ .width = 0, .height = 0 }` and `draw`/`drawClipped` write nothing.
//!
//! ## Geometry
//!
//! `measure` returns physical pixels for `text`: with `n` glyph cells (each
//! decoded code point or malformed byte counts one) and `scale > 0`,
//! `width = (n * 5 + (n - 1) * 1) * scale` with trailing spacing omitted, and
//! `height = 7 * scale`. An empty string measures `{ 0, 0 }`.
//!
//! `draw` places the text cell's top-left corner at integer pixel `(x, y)` and
//! is equivalent to `drawClipped` with a clip covering the whole surface.
//! `drawClipped` additionally restricts writes to a half-open rectangle using
//! the same pixel-center rule as `software.zig`: a pixel is inside when its
//! center `(px + 0.5, py + 0.5)` lies in `clip`. Fractional and negative clip
//! origins round accordingly, and the clip is intersected with the surface
//! pixel bounds. Degenerate, non-finite (NaN/infinite) or non-positive clips
//! draw nothing; clip rectangles may extend beyond the surface.
//!
//! Coordinates use wide integer arithmetic, so large `x`/`y` near the `i32`
//! limits and large `scale` values skip invisible blocks instead of overflowing
//! or looping over off-screen area.
//!
//! ## Compositing and ownership
//!
//! `surface` and `text` are borrowed for the duration of the call only. Nothing
//! is allocated and no state is retained. Each covered pixel is composited
//! individually over the existing destination pixel with `software.blendOver`
//! (straight-alpha source-over), so fully opaque colors write exact RGBA bytes
//! while translucent colors blend; the gap between glyphs and uncovered pixels
//! are never touched. `color.a == 0` writes nothing. Stride padding and pixels
//! outside the surface or clip are never written. These functions invoke no
//! callbacks, so reentrancy is trivial.

const std = @import("std");
const geometry = @import("geometry.zig");
const paint = @import("paint.zig");
const software = @import("software.zig");

pub const Size = geometry.Size;
pub const Rect = geometry.Rect;

/// Width of one glyph cell in font pixels at scale 1.
pub const glyph_width: i32 = 5;
/// Height of one glyph cell in font pixels at scale 1.
pub const glyph_height: i32 = 7;
/// Horizontal gap between adjacent glyphs in pixels at scale 1.
pub const glyph_spacing: i32 = 1;

const rows_per_glyph: usize = 7;
const columns_per_glyph: usize = 5;
const glyph_count: usize = 95;
const first_codepoint: u21 = 0x20;
const last_codepoint: u21 = 0x7E;
const fallback_codepoint: u21 = '?';

/// Row-major glyphs for ASCII 0x20..0x7E. Row 0 is the top row; bit 4 is the
/// leftmost column and bit 0 the rightmost. Unused high bits are always zero.
const glyphs: [glyph_count][rows_per_glyph]u8 = .{
    .{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 }, //  32 space
    .{ 0x04, 0x04, 0x04, 0x04, 0x04, 0x00, 0x04 }, //  33 !
    .{ 0x0A, 0x0A, 0x00, 0x00, 0x00, 0x00, 0x00 }, //  34 "
    .{ 0x0A, 0x0A, 0x1F, 0x0A, 0x1F, 0x0A, 0x0A }, //  35 #
    .{ 0x04, 0x0F, 0x14, 0x0E, 0x05, 0x1E, 0x04 }, //  36 $
    .{ 0x18, 0x19, 0x02, 0x04, 0x08, 0x13, 0x03 }, //  37 %
    .{ 0x0C, 0x12, 0x14, 0x08, 0x15, 0x12, 0x0D }, //  38 &
    .{ 0x04, 0x04, 0x08, 0x00, 0x00, 0x00, 0x00 }, //  39 '
    .{ 0x02, 0x04, 0x08, 0x08, 0x08, 0x04, 0x02 }, //  40 (
    .{ 0x08, 0x04, 0x02, 0x02, 0x02, 0x04, 0x08 }, //  41 )
    .{ 0x00, 0x04, 0x15, 0x0E, 0x15, 0x04, 0x00 }, //  42 *
    .{ 0x00, 0x04, 0x04, 0x1F, 0x04, 0x04, 0x00 }, //  43 +
    .{ 0x00, 0x00, 0x00, 0x00, 0x04, 0x04, 0x08 }, //  44 ,
    .{ 0x00, 0x00, 0x00, 0x1F, 0x00, 0x00, 0x00 }, //  45 -
    .{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x0C, 0x0C }, //  46 .
    .{ 0x01, 0x02, 0x02, 0x04, 0x08, 0x08, 0x10 }, //  47 /
    .{ 0x0E, 0x11, 0x13, 0x15, 0x19, 0x11, 0x0E }, //  48 0
    .{ 0x04, 0x0C, 0x04, 0x04, 0x04, 0x04, 0x0E }, //  49 1
    .{ 0x0E, 0x11, 0x01, 0x02, 0x04, 0x08, 0x1F }, //  50 2
    .{ 0x1E, 0x01, 0x01, 0x0E, 0x01, 0x01, 0x1E }, //  51 3
    .{ 0x02, 0x06, 0x0A, 0x12, 0x1F, 0x02, 0x02 }, //  52 4
    .{ 0x1F, 0x10, 0x10, 0x1E, 0x01, 0x01, 0x1E }, //  53 5
    .{ 0x06, 0x08, 0x10, 0x1E, 0x11, 0x11, 0x0E }, //  54 6
    .{ 0x1F, 0x01, 0x02, 0x04, 0x08, 0x08, 0x08 }, //  55 7
    .{ 0x0E, 0x11, 0x11, 0x0E, 0x11, 0x11, 0x0E }, //  56 8
    .{ 0x0E, 0x11, 0x11, 0x0F, 0x01, 0x02, 0x0C }, //  57 9
    .{ 0x00, 0x0C, 0x0C, 0x00, 0x0C, 0x0C, 0x00 }, //  58 :
    .{ 0x00, 0x0C, 0x0C, 0x00, 0x0C, 0x0C, 0x08 }, //  59 ;
    .{ 0x02, 0x04, 0x08, 0x10, 0x08, 0x04, 0x02 }, //  60 <
    .{ 0x00, 0x00, 0x1F, 0x00, 0x1F, 0x00, 0x00 }, //  61 =
    .{ 0x08, 0x04, 0x02, 0x01, 0x02, 0x04, 0x08 }, //  62 >
    .{ 0x0E, 0x11, 0x01, 0x02, 0x04, 0x00, 0x04 }, //  63 ?
    .{ 0x0E, 0x11, 0x01, 0x0D, 0x15, 0x15, 0x0E }, //  64 @
    .{ 0x04, 0x0A, 0x11, 0x11, 0x1F, 0x11, 0x11 }, //  65 A
    .{ 0x1E, 0x11, 0x11, 0x1E, 0x11, 0x11, 0x1E }, //  66 B
    .{ 0x0E, 0x11, 0x10, 0x10, 0x10, 0x11, 0x0E }, //  67 C
    .{ 0x1C, 0x12, 0x11, 0x11, 0x11, 0x12, 0x1C }, //  68 D
    .{ 0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x1F }, //  69 E
    .{ 0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x10 }, //  70 F
    .{ 0x0E, 0x11, 0x10, 0x17, 0x11, 0x11, 0x0E }, //  71 G
    .{ 0x11, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11 }, //  72 H
    .{ 0x0E, 0x04, 0x04, 0x04, 0x04, 0x04, 0x0E }, //  73 I
    .{ 0x07, 0x02, 0x02, 0x02, 0x02, 0x12, 0x0C }, //  74 J
    .{ 0x11, 0x12, 0x14, 0x18, 0x14, 0x12, 0x11 }, //  75 K
    .{ 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x1F }, //  76 L
    .{ 0x11, 0x1B, 0x15, 0x15, 0x11, 0x11, 0x11 }, //  77 M
    .{ 0x11, 0x19, 0x15, 0x15, 0x13, 0x11, 0x11 }, //  78 N
    .{ 0x0E, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E }, //  79 O
    .{ 0x1E, 0x11, 0x11, 0x1E, 0x10, 0x10, 0x10 }, //  80 P
    .{ 0x0E, 0x11, 0x11, 0x11, 0x15, 0x12, 0x0D }, //  81 Q
    .{ 0x1E, 0x11, 0x11, 0x1E, 0x14, 0x12, 0x11 }, //  82 R
    .{ 0x0F, 0x10, 0x10, 0x0E, 0x01, 0x01, 0x1E }, //  83 S
    .{ 0x1F, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04 }, //  84 T
    .{ 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E }, //  85 U
    .{ 0x11, 0x11, 0x11, 0x11, 0x11, 0x0A, 0x04 }, //  86 V
    .{ 0x11, 0x11, 0x11, 0x15, 0x15, 0x15, 0x0A }, //  87 W
    .{ 0x11, 0x11, 0x0A, 0x04, 0x0A, 0x11, 0x11 }, //  88 X
    .{ 0x11, 0x11, 0x0A, 0x04, 0x04, 0x04, 0x04 }, //  89 Y
    .{ 0x1F, 0x01, 0x02, 0x04, 0x08, 0x10, 0x1F }, //  90 Z
    .{ 0x0E, 0x08, 0x08, 0x08, 0x08, 0x08, 0x0E }, //  91 [
    .{ 0x10, 0x08, 0x08, 0x04, 0x02, 0x02, 0x01 }, //  92 backslash
    .{ 0x0E, 0x02, 0x02, 0x02, 0x02, 0x02, 0x0E }, //  93 ]
    .{ 0x04, 0x0A, 0x11, 0x00, 0x00, 0x00, 0x00 }, //  94 ^
    .{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x1F }, //  95 _
    .{ 0x08, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00 }, //  96 `
    .{ 0x00, 0x00, 0x0E, 0x01, 0x0F, 0x11, 0x0F }, //  97 a
    .{ 0x10, 0x10, 0x16, 0x19, 0x11, 0x11, 0x1E }, //  98 b
    .{ 0x00, 0x00, 0x0E, 0x11, 0x10, 0x11, 0x0E }, //  99 c
    .{ 0x01, 0x01, 0x0D, 0x13, 0x11, 0x11, 0x0F }, // 100 d
    .{ 0x00, 0x00, 0x0E, 0x11, 0x1F, 0x10, 0x0E }, // 101 e
    .{ 0x06, 0x09, 0x08, 0x1C, 0x08, 0x08, 0x08 }, // 102 f
    .{ 0x00, 0x0F, 0x11, 0x11, 0x0F, 0x01, 0x0E }, // 103 g
    .{ 0x10, 0x10, 0x16, 0x19, 0x11, 0x11, 0x11 }, // 104 h
    .{ 0x04, 0x00, 0x0C, 0x04, 0x04, 0x04, 0x0E }, // 105 i
    .{ 0x02, 0x00, 0x06, 0x02, 0x02, 0x12, 0x0C }, // 106 j
    .{ 0x10, 0x10, 0x11, 0x12, 0x1C, 0x12, 0x11 }, // 107 k
    .{ 0x0C, 0x04, 0x04, 0x04, 0x04, 0x04, 0x0E }, // 108 l
    .{ 0x00, 0x00, 0x1A, 0x15, 0x15, 0x11, 0x11 }, // 109 m
    .{ 0x00, 0x00, 0x16, 0x19, 0x11, 0x11, 0x11 }, // 110 n
    .{ 0x00, 0x00, 0x0E, 0x11, 0x11, 0x11, 0x0E }, // 111 o
    .{ 0x00, 0x1E, 0x11, 0x11, 0x1E, 0x10, 0x10 }, // 112 p
    .{ 0x00, 0x0F, 0x11, 0x11, 0x0F, 0x01, 0x01 }, // 113 q
    .{ 0x00, 0x00, 0x16, 0x19, 0x10, 0x10, 0x10 }, // 114 r
    .{ 0x00, 0x00, 0x0F, 0x10, 0x0E, 0x01, 0x1E }, // 115 s
    .{ 0x00, 0x04, 0x04, 0x1F, 0x04, 0x04, 0x06 }, // 116 t
    .{ 0x00, 0x00, 0x11, 0x11, 0x11, 0x11, 0x0F }, // 117 u
    .{ 0x00, 0x00, 0x11, 0x11, 0x11, 0x0A, 0x04 }, // 118 v
    .{ 0x00, 0x00, 0x11, 0x11, 0x15, 0x15, 0x0A }, // 119 w
    .{ 0x00, 0x00, 0x11, 0x0A, 0x04, 0x0A, 0x11 }, // 120 x
    .{ 0x00, 0x11, 0x11, 0x11, 0x0F, 0x01, 0x0E }, // 121 y
    .{ 0x00, 0x00, 0x1F, 0x02, 0x04, 0x08, 0x1F }, // 122 z
    .{ 0x06, 0x08, 0x08, 0x10, 0x08, 0x08, 0x06 }, // 123 {
    .{ 0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04 }, // 124 |
    .{ 0x0C, 0x02, 0x02, 0x01, 0x02, 0x02, 0x0C }, // 125 }
    .{ 0x00, 0x00, 0x00, 0x08, 0x15, 0x02, 0x00 }, // 126 ~
};

fn glyphFor(codepoint: u21) *const [rows_per_glyph]u8 {
    if (codepoint >= first_codepoint and codepoint <= last_codepoint) {
        return &glyphs[@intCast(codepoint - first_codepoint)];
    }
    return &glyphs[@intCast(fallback_codepoint - first_codepoint)];
}

const Decoded = struct {
    codepoint: u21,
    len: usize,
};

/// Decodes one glyph cell starting at `index`. Any byte that cannot begin a
/// complete, well-formed UTF-8 sequence yields the fallback code point and
/// consumes exactly one byte, so malformed input always makes progress.
fn decodeAt(text: []const u8, index: usize) Decoded {
    const lead = text[index];
    if (lead < 0x80) return .{ .codepoint = lead, .len = 1 };

    const len: usize = std.unicode.utf8ByteSequenceLength(lead) catch
        return .{ .codepoint = fallback_codepoint, .len = 1 };
    if (len > text.len - index) return .{ .codepoint = fallback_codepoint, .len = 1 };
    const codepoint = std.unicode.utf8Decode(text[index .. index + len]) catch
        return .{ .codepoint = fallback_codepoint, .len = 1 };
    return .{ .codepoint = codepoint, .len = len };
}

/// Measures single-line `text` in physical pixels at integer `scale`.
///
/// With `n` glyph cells (each decoded code point or malformed byte counts one)
/// and `scale > 0`, width is `(n * 5 + (n - 1) * 1) * scale` and height is
/// `7 * scale`; trailing spacing is omitted. Empty text or `scale == 0` returns
/// `{ .width = 0, .height = 0 }`. No allocation occurs and `text` is borrowed
/// only for the call.
pub fn measure(text: []const u8, scale: u32) Size {
    if (scale == 0 or text.len == 0) return .{};

    var count: i128 = 0;
    var index: usize = 0;
    while (index < text.len) {
        const decoded = decodeAt(text, index);
        index += decoded.len;
        count += 1;
    }

    const n: f64 = @floatFromInt(count);
    const cells = n * @as(f64, @floatFromInt(glyph_width)) +
        @max(n - 1.0, 0.0) * @as(f64, @floatFromInt(glyph_spacing));
    const s: f64 = @floatFromInt(scale);
    return .{
        .width = @floatCast(cells * s),
        .height = @floatCast(@as(f64, @floatFromInt(glyph_height)) * s),
    };
}

/// Draws `text` with its top-left corner at pixel `(x, y)` and no clip beyond
/// the surface bounds. See the module documentation for text, scale, clipping
/// and compositing behavior. No allocation occurs.
pub fn draw(
    surface: *software.Surface,
    text: []const u8,
    x: i32,
    y: i32,
    color: paint.Color,
    scale: u32,
) void {
    if (scale == 0 or color.a == 0 or surface.width == 0 or surface.height == 0) return;
    drawInBox(surface, text, x, y, color, scale, .{
        .x0 = 0,
        .x1 = surface.width,
        .y0 = 0,
        .y1 = surface.height,
    });
}

/// Draws `text` like `draw`, restricted to pixels whose center lies inside the
/// half-open `clip` rectangle and inside the surface. Degenerate, non-finite or
/// non-positive clips draw nothing. No allocation occurs.
pub fn drawClipped(
    surface: *software.Surface,
    text: []const u8,
    x: i32,
    y: i32,
    color: paint.Color,
    scale: u32,
    clip: Rect,
) void {
    if (scale == 0 or color.a == 0 or surface.width == 0 or surface.height == 0) return;
    const box = clipPixelBox(clip, surface) orelse return;
    drawInBox(surface, text, x, y, color, scale, box);
}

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

fn clipPixelBox(clip: Rect, surface: *const software.Surface) ?PixelBox {
    if (!std.math.isFinite(clip.x) or !std.math.isFinite(clip.y) or
        !std.math.isFinite(clip.width) or !std.math.isFinite(clip.height))
    {
        return null;
    }
    if (!(clip.width > 0) or !(clip.height > 0)) return null;
    const xs = axisSpan(clip.x, clip.width, surface.width) orelse return null;
    const ys = axisSpan(clip.y, clip.height, surface.height) orelse return null;
    return .{ .x0 = xs.start, .x1 = xs.end, .y0 = ys.start, .y1 = ys.end };
}

fn glyphBit(column: usize) u8 {
    return @as(u8, 0x10) >> @intCast(column);
}

fn drawInBox(
    surface: *software.Surface,
    text: []const u8,
    x: i32,
    y: i32,
    color: paint.Color,
    scale: u32,
    box: PixelBox,
) void {
    const scale_i: i128 = @intCast(scale);
    const advance: i128 = @as(i128, @intCast(glyph_width + glyph_spacing)) * scale_i;
    const glyph_extent: i128 = @as(i128, @intCast(glyph_width)) * scale_i;
    const box_x0: i128 = @intCast(box.x0);
    const box_x1: i128 = @intCast(box.x1);
    const pen_y: i128 = @intCast(y);
    var pen_x: i128 = @intCast(x);
    var index: usize = 0;

    while (index < text.len) {
        const decoded = decodeAt(text, index);
        index += decoded.len;
        // Glyph origins increase monotonically because scale >= 1, so once the
        // next cell starts right of the clip nothing later can be visible.
        if (pen_x >= box_x1) break;
        if (pen_x + glyph_extent > box_x0) {
            drawGlyph(surface, glyphFor(decoded.codepoint), pen_x, pen_y, scale_i, color, box);
        }
        pen_x += advance;
    }
}

fn drawGlyph(
    surface: *software.Surface,
    glyph: *const [rows_per_glyph]u8,
    pen_x: i128,
    pen_y: i128,
    scale: i128,
    color: paint.Color,
    box: PixelBox,
) void {
    const box_x0: i128 = @intCast(box.x0);
    const box_x1: i128 = @intCast(box.x1);
    const box_y0: i128 = @intCast(box.y0);
    const box_y1: i128 = @intCast(box.y1);

    for (glyph, 0..) |bits, row| {
        if (bits == 0) continue;
        const py0 = pen_y + @as(i128, @intCast(row)) * scale;
        const py1 = py0 + scale;
        if (py1 <= box_y0 or py0 >= box_y1) continue;
        const y0: usize = @intCast(@max(py0, box_y0));
        const y1: usize = @intCast(@min(py1, box_y1));
        if (y1 <= y0) continue;

        for (0..columns_per_glyph) |column| {
            if ((bits & glyphBit(column)) == 0) continue;
            const px0 = pen_x + @as(i128, @intCast(column)) * scale;
            const px1 = px0 + scale;
            if (px1 <= box_x0 or px0 >= box_x1) continue;
            const x0: usize = @intCast(@max(px0, box_x0));
            const x1: usize = @intCast(@min(px1, box_x1));
            if (x1 <= x0) continue;
            fillPixels(surface, x0, x1, y0, y1, color);
        }
    }
}

fn fillPixels(
    surface: *software.Surface,
    x0: usize,
    x1: usize,
    y0: usize,
    y1: usize,
    color: paint.Color,
) void {
    for (y0..y1) |py| {
        var offset = surface.byteOffset(x0, py);
        for (x0..x1) |_| {
            const dst = [4]u8{
                surface.pixels[offset],
                surface.pixels[offset + 1],
                surface.pixels[offset + 2],
                surface.pixels[offset + 3],
            };
            const blended = software.blendOver(dst, color);
            surface.pixels[offset] = blended[0];
            surface.pixels[offset + 1] = blended[1];
            surface.pixels[offset + 2] = blended[2];
            surface.pixels[offset + 3] = blended[3];
            offset += software.bytes_per_pixel;
        }
    }
}

const testing = std.testing;
const Color = paint.Color;

fn expectPixel(surface: software.Surface, x: usize, y: usize, expected: Color) !void {
    const bytes = surface.getPixel(x, y);
    const actual = Color.init(bytes[0], bytes[1], bytes[2], bytes[3]);
    try testing.expect(actual.eql(expected));
}

fn fillSurface(surface: software.Surface, color: Color) void {
    for (0..surface.height) |y| {
        for (0..surface.width) |x| {
            const offset = surface.byteOffset(x, y);
            surface.pixels[offset] = color.r;
            surface.pixels[offset + 1] = color.g;
            surface.pixels[offset + 2] = color.b;
            surface.pixels[offset + 3] = color.a;
        }
    }
}

/// Independent reference for one glyph drawn over a solid background: maps
/// every surface pixel back to its font cell and checks the whole surface.
fn expectGlyphPixels(
    surface: software.Surface,
    ch: u8,
    origin_x: i32,
    origin_y: i32,
    scale: u32,
    foreground: Color,
    background: Color,
) !void {
    const glyph = glyphFor(ch);
    const scale_i: i64 = @intCast(scale);
    const width_i: i64 = glyph_width;
    const height_i: i64 = glyph_height;
    for (0..surface.height) |py| {
        for (0..surface.width) |px| {
            const dx = @as(i64, @intCast(px)) - @as(i64, origin_x);
            const dy = @as(i64, @intCast(py)) - @as(i64, origin_y);
            const column = @divFloor(dx, scale_i);
            const row = @divFloor(dy, scale_i);
            var expected = background;
            if (column >= 0 and column < width_i and row >= 0 and row < height_i) {
                const shift: u3 = @intCast(column);
                const mask = @as(u8, 0x10) >> shift;
                if ((glyph[@intCast(row)] & mask) != 0) expected = foreground;
            }
            try expectPixel(surface, px, py, expected);
        }
    }
}

test "font table covers printable ASCII with five-bit rows and a visible fallback" {
    try testing.expectEqual(@as(usize, 95), glyphs.len);
    for (glyphs, 0..) |glyph, index| {
        var any = false;
        for (glyph) |row| {
            try testing.expectEqual(@as(u8, 0), row & 0xE0);
            if (row != 0) any = true;
        }
        if (index == 0) {
            try testing.expect(!any);
        } else {
            try testing.expect(any);
        }
    }

    for (0x20..0x7F) |codepoint| {
        try testing.expect(glyphFor(@intCast(codepoint)) == &glyphs[codepoint - 0x20]);
    }

    // Spot-check a few glyph shapes to guard against bit-order mistakes.
    try testing.expectEqualSlices(u8, &[_]u8{ 0x04, 0x0A, 0x11, 0x11, 0x1F, 0x11, 0x11 }, glyphFor('A'));
    try testing.expectEqualSlices(u8, &[_]u8{ 0x04, 0x04, 0x04, 0x04, 0x04, 0x00, 0x04 }, glyphFor('!'));
    try testing.expectEqualSlices(u8, &[_]u8{ 0x1E, 0x11, 0x11, 0x1E, 0x11, 0x11, 0x1E }, glyphFor('B'));

    // Unsupported and non-ASCII code points share the non-empty '?' fallback.
    const question = &glyphs['?' - 0x20];
    try testing.expect(glyphFor('?') == question);
    try testing.expect(glyphFor('\n') == question);
    try testing.expect(glyphFor(0x7F) == question);
    try testing.expect(glyphFor(0xE9) == question); // é
    try testing.expect(glyphFor(0x4F60) == question); // 你
    try testing.expect(glyphFor(0x1F600) == question); // emoji
}

test "measure computes monospace extents in physical pixels" {
    const zero = Size{ .width = 0, .height = 0 };
    try testing.expect(measure("", 1).eql(zero));
    try testing.expect(measure("", 4).eql(zero));
    try testing.expect(measure("a", 1).eql(.{ .width = 5, .height = 7 }));
    try testing.expect(measure("ab", 1).eql(.{ .width = 11, .height = 7 }));
    try testing.expect(measure("Hi!", 2).eql(.{ .width = 34, .height = 14 }));
    // 5 glyphs: 5 * 5 + 4 * 1 = 29, scaled by 3.
    try testing.expect(measure("abcde", 3).eql(.{ .width = 87, .height = 21 }));
    try testing.expect(measure("ab", 1000).eql(.{ .width = 11000, .height = 7000 }));

    // A multi-byte code point is still one fallback glyph cell.
    try testing.expect(measure("é", 1).eql(.{ .width = 5, .height = 7 }));
    try testing.expect(measure("AéB", 1).eql(.{ .width = 17, .height = 7 }));
    try testing.expect(measure("你好", 2).eql(.{ .width = 22, .height = 14 }));
    try testing.expect(measure("\u{1F600}", 1).eql(.{ .width = 5, .height = 7 }));

    // Each malformed byte counts as one fallback glyph.
    try testing.expect(measure("\xFF", 1).eql(.{ .width = 5, .height = 7 }));
    try testing.expect(measure("\xC0\xAF", 1).eql(.{ .width = 11, .height = 7 }));
    try testing.expect(measure("\xE2\x82", 1).eql(.{ .width = 11, .height = 7 }));

    // Zero scale collapses measurement; huge scale stays finite.
    try testing.expect(measure("abc", 0).eql(zero));
    try testing.expect(measure("", 0).eql(zero));
    const huge = measure("A", std.math.maxInt(u32));
    try testing.expect(std.math.isFinite(huge.width) and huge.width > 0);
    try testing.expect(std.math.isFinite(huge.height) and huge.height > 0);
}

test "draw writes exact opaque pixels on a 20x12 surface and advances by spacing" {
    var pixels: [20 * 12 * software.bytes_per_pixel]u8 = undefined;
    var surface = try software.Surface.init(pixels[0..], 20, 12, 20 * software.bytes_per_pixel);

    fillSurface(surface, Color.black);
    draw(&surface, "A", 0, 0, Color.white, 1);
    try expectGlyphPixels(surface, 'A', 0, 0, 1, Color.white, Color.black);

    fillSurface(surface, Color.black);
    draw(&surface, "Hi!", 1, 2, Color.white, 1);

    // 'H' occupies columns 1..5; row 3 is its full crossbar.
    try expectPixel(surface, 1, 2, Color.white);
    try expectPixel(surface, 5, 2, Color.white);
    try expectPixel(surface, 3, 2, Color.black);
    for (1..6) |x| try expectPixel(surface, x, 5, Color.white);
    // Spacing columns are one pixel wide and untouched.
    for (2..9) |y| try expectPixel(surface, 6, y, Color.black);

    // 'i' starts at x = 7: dot at row 0, gap at row 1, body from row 2.
    try expectPixel(surface, 9, 2, Color.white);
    try expectPixel(surface, 7, 2, Color.black);
    try expectPixel(surface, 9, 3, Color.black);
    try expectPixel(surface, 7, 4, Color.black);
    try expectPixel(surface, 8, 4, Color.white);
    try expectPixel(surface, 9, 4, Color.white);
    try expectPixel(surface, 7, 8, Color.black);
    try expectPixel(surface, 8, 8, Color.white);
    try expectPixel(surface, 9, 8, Color.white);
    try expectPixel(surface, 10, 8, Color.white);
    try expectPixel(surface, 11, 8, Color.black);

    // '!' starts at x = 13: gap at row 5 and dot on row 6.
    try expectPixel(surface, 15, 2, Color.white);
    try expectPixel(surface, 13, 2, Color.black);
    try expectPixel(surface, 15, 7, Color.black);
    try expectPixel(surface, 15, 8, Color.white);
    for (2..9) |y| try expectPixel(surface, 12, y, Color.black);

    // Rows outside the 7-pixel cell and the area right of the text stay clear.
    for (0..12) |y| {
        try expectPixel(surface, 0, y, Color.black);
        try expectPixel(surface, 18, y, Color.black);
        try expectPixel(surface, 19, y, Color.black);
    }
    for (0..20) |x| {
        try expectPixel(surface, x, 0, Color.black);
        try expectPixel(surface, x, 1, Color.black);
        try expectPixel(surface, x, 9, Color.black);
        try expectPixel(surface, x, 10, Color.black);
        try expectPixel(surface, x, 11, Color.black);
    }
    try testing.expect(measure("Hi!", 1).eql(.{ .width = 17, .height = 7 }));
}

test "scale expands font pixels into blocks and clips at surface edges" {
    var pixels: [20 * 12 * software.bytes_per_pixel]u8 = undefined;
    var surface = try software.Surface.init(pixels[0..], 20, 12, 20 * software.bytes_per_pixel);
    const black = Color.black;
    const white = Color.white;

    // '!' at scale 2: the 2x2 blocks for column 2 cover x = 5..6; rows 0..4
    // cover y = 1..10 and row 5 is blank. Descender-free row 6 falls off the
    // 12-pixel surface.
    fillSurface(surface, black);
    draw(&surface, "!", 1, 1, white, 2);
    for (0..12) |py| {
        for (0..20) |px| {
            const on = (px == 5 or px == 6) and py >= 1 and py <= 10;
            try expectPixel(surface, px, py, if (on) white else black);
        }
    }

    // Negative origins clip on the top and left; scale 3 stays block aligned.
    fillSurface(surface, black);
    draw(&surface, "B", -5, -4, white, 3);
    try expectGlyphPixels(surface, 'B', -5, -4, 3, white, black);

    // Negative and right-edge origins clip without wrapping to another row.
    fillSurface(surface, black);
    draw(&surface, "B", -3, 0, white, 1);
    try expectGlyphPixels(surface, 'B', -3, 0, 1, white, black);

    fillSurface(surface, black);
    draw(&surface, "B", 18, 9, white, 1);
    try expectGlyphPixels(surface, 'B', 18, 9, 1, white, black);

    fillSurface(surface, black);
    draw(&surface, "B", 18, 0, white, 1);
    try expectGlyphPixels(surface, 'B', 18, 0, 1, white, black);
}

test "drawClipped restricts writes to pixel centers inside the half-open clip" {
    var pixels: [20 * 12 * software.bytes_per_pixel]u8 = undefined;
    var surface = try software.Surface.init(pixels[0..], 20, 12, 20 * software.bytes_per_pixel);
    const black = Color.black;
    const white = Color.white;

    // Integer clip: x in [5, 7), y in [1, 4) selects pixels 5..6 and 1..3.
    fillSurface(surface, black);
    drawClipped(&surface, "!", 1, 1, white, 2, .{ .x = 5, .y = 1, .width = 2, .height = 3 });
    for (0..12) |py| {
        for (0..20) |px| {
            const on = (px == 5 or px == 6) and py >= 1 and py <= 3;
            try expectPixel(surface, px, py, if (on) white else black);
        }
    }

    // Fractional and negative clip: x in [1.5, 3.75) covers pixel centers
    // 1.5, 2.5 and 3.5 (pixels 1..3); y in [-0.5, 2.5) covers centers 0.5 and
    // 1.5 (pixels 0..1). For 'A', (2, 0) from row 0 and (1, 1), (3, 1) from
    // row 1 survive.
    fillSurface(surface, black);
    drawClipped(&surface, "A", 0, 0, white, 1, .{ .x = 1.5, .y = -0.5, .width = 2.25, .height = 3.0 });
    for (0..12) |py| {
        for (0..20) |px| {
            const on = (px == 2 and py == 0) or (py == 1 and (px == 1 or px == 3));
            try expectPixel(surface, px, py, if (on) white else black);
        }
    }

    // A clip strictly inside the glyph cuts a hole in its middle: B row 2 has
    // no pixel at column 2, while row 3 is solid across columns 0..3.
    fillSurface(surface, black);
    drawClipped(&surface, "B", 0, 0, white, 1, .{ .x = 2, .y = 2, .width = 2, .height = 2 });
    for (0..12) |py| {
        for (0..20) |px| {
            const on = py == 3 and (px == 2 or px == 3);
            try expectPixel(surface, px, py, if (on) white else black);
        }
    }

    // Clips extending beyond the surface clamp to it and match unclipped draw.
    var unclipped_pixels: [20 * 12 * software.bytes_per_pixel]u8 = undefined;
    var clipped_pixels: [20 * 12 * software.bytes_per_pixel]u8 = undefined;
    var unclipped = try software.Surface.init(unclipped_pixels[0..], 20, 12, 20 * software.bytes_per_pixel);
    var clipped = try software.Surface.init(clipped_pixels[0..], 20, 12, 20 * software.bytes_per_pixel);
    fillSurface(unclipped, black);
    fillSurface(clipped, black);
    draw(&unclipped, "Hello", 1, 2, white, 1);
    drawClipped(&clipped, "Hello", 1, 2, white, 1, .{ .x = -10.5, .y = -3.25, .width = 100, .height = 100 });
    try testing.expectEqualSlices(u8, unclipped_pixels[0..], clipped_pixels[0..]);

    fillSurface(clipped, black);
    drawClipped(&clipped, "Hello", 1, 2, white, 1, .{ .x = 0, .y = 0, .width = 20, .height = 12 });
    try testing.expectEqualSlices(u8, unclipped_pixels[0..], clipped_pixels[0..]);

    // Degenerate, non-finite, negative and non-overlapping clips draw nothing.
    const empty_clips = [_]Rect{
        .{ .x = 18, .y = 10, .width = 5, .height = 5 },
        .{ .x = 20, .y = 0, .width = 5, .height = 12 },
        .{ .x = 0, .y = 12, .width = 20, .height = 1 },
        .{ .x = 0, .y = 0, .width = 0, .height = 5 },
        .{ .x = 0, .y = 0, .width = 5, .height = 0 },
        .{ .x = 0, .y = 0, .width = -3, .height = 5 },
        .{ .x = 0, .y = 0, .width = 5, .height = -1 },
        .{ .x = std.math.nan(f32), .y = 0, .width = 5, .height = 5 },
        .{ .x = 0, .y = std.math.inf(f32), .width = 5, .height = 5 },
        .{ .x = 0, .y = 0, .width = std.math.inf(f32), .height = 5 },
        .{ .x = 0, .y = 0, .width = 5, .height = -std.math.inf(f32) },
    };
    for (empty_clips) |clip| {
        fillSurface(surface, black);
        drawClipped(&surface, "B", 0, 0, white, 2, clip);
        for (0..12) |py| {
            for (0..20) |px| try expectPixel(surface, px, py, black);
        }
    }
}

test "drawing never touches stride padding or pixels outside the clip" {
    const stride = 8 * software.bytes_per_pixel + 12;
    var pixels: [8 * stride]u8 = undefined;
    @memset(pixels[0..], 0x55);
    var surface = try software.Surface.init(pixels[0..], 8, 8, stride);
    const untouched = Color.init(0x55, 0x55, 0x55, 0x55);

    drawClipped(&surface, "B", 0, 0, Color.white, 1, .{ .x = -5, .y = -5, .width = 100, .height = 100 });

    const glyph = glyphFor('B');
    for (0..8) |y| {
        for (0..8) |x| {
            var expected = untouched;
            if (x < 5 and y < 7) {
                const shift: u3 = @intCast(x);
                if ((glyph[y] & (@as(u8, 0x10) >> shift)) != 0) expected = Color.white;
            }
            try expectPixel(surface, x, y, expected);
        }
        for (8 * software.bytes_per_pixel..stride) |pad| {
            try testing.expectEqual(@as(u8, 0x55), pixels[y * stride + pad]);
        }
    }
}

test "translucent colors blend per pixel and transparent colors write nothing" {
    var pixels: [20 * 12 * software.bytes_per_pixel]u8 = undefined;
    var surface = try software.Surface.init(pixels[0..], 20, 12, 20 * software.bytes_per_pixel);
    const background = Color.init(30, 60, 90, 255);
    const tint = Color.init(240, 120, 40, 128);

    fillSurface(surface, background);
    draw(&surface, "B", 2, 3, tint, 1);

    const glyph = glyphFor('B');
    const blended_bytes = software.blendOver(
        [4]u8{ background.r, background.g, background.b, background.a },
        tint,
    );
    const blended = Color.init(blended_bytes[0], blended_bytes[1], blended_bytes[2], blended_bytes[3]);
    try testing.expect(!blended.eql(background));
    try testing.expect(!blended.eql(tint));

    for (0..12) |py| {
        for (0..20) |px| {
            var covered = false;
            if (px >= 2 and px < 2 + 5 and py >= 3 and py < 3 + 7) {
                const shift: u3 = @intCast(px - 2);
                covered = (glyph[py - 3] & (@as(u8, 0x10) >> shift)) != 0;
            }
            try expectPixel(surface, px, py, if (covered) blended else background);
        }
    }

    // Translucent source over a transparent destination follows blendOver.
    fillSurface(surface, Color.transparent);
    const translucent = Color.init(200, 100, 50, 128);
    draw(&surface, "!", 0, 0, translucent, 1);
    const over_clear = software.blendOver(.{ 0, 0, 0, 0 }, translucent);
    const over_clear_color = Color.init(over_clear[0], over_clear[1], over_clear[2], over_clear[3]);
    for (0..12) |py| {
        for (0..20) |px| {
            const covered = px == 2 and (py <= 4 or py == 6);
            const expected = if (covered) over_clear_color else Color.transparent;
            try expectPixel(surface, px, py, expected);
        }
    }

    // Fully transparent colors change nothing, with or without a clip.
    var before: [20 * 12 * software.bytes_per_pixel]u8 = undefined;
    fillSurface(surface, background);
    draw(&surface, "B", 2, 3, tint, 1);
    @memcpy(before[0..], pixels[0..]);
    draw(&surface, "B", 2, 3, Color.init(255, 0, 0, 0), 1);
    drawClipped(&surface, "B", 2, 3, Color.init(255, 0, 0, 0), 1, .{ .x = 0, .y = 0, .width = 20, .height = 12 });
    try testing.expectEqualSlices(u8, before[0..], pixels[0..]);
}

test "invalid and unsupported UTF-8 renders deterministic fallbacks without trapping" {
    var pixels: [40 * 12 * software.bytes_per_pixel]u8 = undefined;
    var reference_pixels: [40 * 12 * software.bytes_per_pixel]u8 = undefined;
    var surface = try software.Surface.init(pixels[0..], 40, 12, 40 * software.bytes_per_pixel);
    var reference = try software.Surface.init(reference_pixels[0..], 40, 12, 40 * software.bytes_per_pixel);

    const cases = [_]struct { input: []const u8, fallback: []const u8 }{
        .{ .input = "\xFF", .fallback = "?" },
        .{ .input = "\x80\x80", .fallback = "??" },
        .{ .input = "A\xFFB", .fallback = "A?B" },
        .{ .input = "\xC0\xAF", .fallback = "??" }, // overlong encoding
        .{ .input = "\xE2\x82", .fallback = "??" }, // truncated sequence
        .{ .input = "\xE2A", .fallback = "?A" }, // invalid lead recovers on next byte
        .{ .input = "\xED\xA0\x80", .fallback = "???" }, // surrogate half
        .{ .input = "\xF4\x90\x80\x80", .fallback = "????" }, // above U+10FFFF
        .{ .input = "A\xE2\x82B", .fallback = "A??B" },
        .{ .input = "AéB", .fallback = "A?B" },
        .{ .input = "你好", .fallback = "??" },
        .{ .input = "\xE2\x82\xAC", .fallback = "?" }, // valid euro sign, unsupported
    };

    for (cases) |case| {
        try testing.expect(measure(case.input, 1).eql(measure(case.fallback, 1)));
        fillSurface(surface, Color.black);
        fillSurface(reference, Color.black);
        draw(&surface, case.input, 0, 0, Color.white, 1);
        draw(&reference, case.fallback, 0, 0, Color.white, 1);
        try testing.expectEqualSlices(u8, pixels[0..], reference_pixels[0..]);

        fillSurface(surface, Color.black);
        fillSurface(reference, Color.black);
        draw(&surface, case.input, -4, 3, Color.init(200, 220, 255, 180), 2);
        draw(&reference, case.fallback, -4, 3, Color.init(200, 220, 255, 180), 2);
        try testing.expectEqualSlices(u8, pixels[0..], reference_pixels[0..]);
    }
}

test "large coordinates and scales clip without overflow or huge loops" {
    var pixels: [20 * 12 * software.bytes_per_pixel]u8 = undefined;
    var surface = try software.Surface.init(pixels[0..], 20, 12, 20 * software.bytes_per_pixel);
    const black = Color.black;
    const white = Color.white;

    const max_i32 = std.math.maxInt(i32);
    const min_i32 = std.math.minInt(i32);
    const max_u32 = std.math.maxInt(u32);

    // Far-away origins at extreme scales produce no writes and no traps.
    fillSurface(surface, black);
    draw(&surface, "A", min_i32, min_i32, white, 1);
    draw(&surface, "A", max_i32 - 3, max_i32 - 3, white, 1);
    draw(&surface, "A", max_i32, max_i32, white, max_u32);
    draw(&surface, "A", min_i32, max_i32, white, max_u32);
    draw(&surface, "A", max_i32, min_i32, white, max_u32);
    draw(&surface, "A", min_i32, 0, white, max_u32);
    drawClipped(&surface, "A", 0, 0, white, max_u32, .{ .x = 2, .y = 0, .width = 3, .height = 2 });
    for (0..12) |py| {
        for (0..20) |px| try expectPixel(surface, px, py, black);
    }

    // A huge scale never loops over off-screen blocks: row 0 of 'B' covers
    // x in [0, 4M) and y in [0, 1M), so it paints the whole small surface.
    fillSurface(surface, black);
    draw(&surface, "B", 0, 0, white, 1_000_000);
    for (0..12) |py| {
        for (0..20) |px| try expectPixel(surface, px, py, white);
    }

    // Shifting the same huge glyph left by 4.5M pixels leaves only column 4
    // blocks possibly visible, and B row 0 has no pixel in column 4; later
    // glyph rows start below the surface.
    fillSurface(surface, black);
    draw(&surface, "B", -4_500_000, 0, white, 1_000_000);
    for (0..12) |py| {
        for (0..20) |px| try expectPixel(surface, px, py, black);
    }

    // A huge multi-glyph string breaks out once the pen passes the surface.
    fillSurface(surface, black);
    draw(&surface, "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", -10, 0, white, 7);
    try expectGlyphPixels(surface, 'A', -10, 0, 7, white, black);
}

test "zero scale and empty surfaces are safe no-ops" {
    var pixels: [20 * 12 * software.bytes_per_pixel]u8 = undefined;
    var surface = try software.Surface.init(pixels[0..], 20, 12, 20 * software.bytes_per_pixel);
    fillSurface(surface, Color.black);
    var before: [20 * 12 * software.bytes_per_pixel]u8 = undefined;
    @memcpy(before[0..], pixels[0..]);

    draw(&surface, "Hello", 0, 0, Color.white, 0);
    drawClipped(&surface, "Hello", 0, 0, Color.white, 0, .{ .x = 0, .y = 0, .width = 20, .height = 12 });
    try testing.expectEqualSlices(u8, before[0..], pixels[0..]);

    const zero = Size{ .width = 0, .height = 0 };
    try testing.expect(measure("Hello", 0).eql(zero));
    try testing.expect(measure("", 0).eql(zero));

    var empty_pixels: [0]u8 = .{};
    var empty_surface = try software.Surface.init(empty_pixels[0..], 0, 0, 0);
    draw(&empty_surface, "Hello", 0, 0, Color.white, 1);
    drawClipped(&empty_surface, "Hello", 0, 0, Color.white, 1, .{ .x = 0, .y = 0, .width = 10, .height = 10 });
}
