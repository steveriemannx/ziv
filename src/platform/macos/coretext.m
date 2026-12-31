// Native macOS CoreText font service behind the C contract in coretext.h.
//
// Threading and ownership:
// - All entry points are main-thread only. The engine is not reentrant: one
//   draw at a time may use its scratch mask.
// - Every CoreFoundation object created here is released on every path before
//   the function returns; no Objective-C objects are allocated, so ARC has
//   nothing to retain across calls. Each public entry point runs inside an
//   autorelease pool for framework internals.
// - The engine owns one reusable 8-bit coverage mask buffer. It grows with
//   realloc and is freed by `ziv_coretext_engine_destroy`; if growth fails the
//   previous buffer is kept and the draw reports failure without writing to the
//   caller's surface.
// - Rasterization produces a grayscale coverage mask (8 bits per pixel) that
//   the Zig adapter composites through `software.blendOver`. The mask is
//   invalidated by the next rasterize call on the same engine or by destroy.

#import <CoreText/CoreText.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

#include "coretext.h"

#include <limits.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

// Physical font sizes above this are clamped so absurd finite logical sizes
// cannot overflow metrics or make CoreText allocate pathological outlines. The
// resulting draw is clipped to the surface anyway.
#define ZIV_CORETEXT_MAX_FONT_PX 16384.0
#define ZIV_CORETEXT_GLYPH_PAD_PX 2.0

struct ZivCoreTextEngine {
    uint8_t *mask_data;
    size_t mask_capacity;
};

static double ZivFiniteNonNegative(double value) {
    if (!isfinite(value) || value < 0.0) return 0.0;
    return value;
}

static void ZivZeroMetrics(ZivCoreTextMetrics *out) {
    if (out == NULL) return;
    out->width = 0.0;
    out->height = 0.0;
    out->ascent = 0.0;
    out->descent = 0.0;
    out->line_height = 0.0;
}

static void ZivZeroMask(ZivCoreTextMask *out) {
    if (out == NULL) return;
    out->pixels = NULL;
    out->x = 0;
    out->y = 0;
    out->width = 0;
    out->height = 0;
}

static int ZivPhysicalFontSize(double font_size, double scale, double *out_font_px) {
    if (!isfinite(font_size) || !(font_size > 0.0)) return 0;
    if (!isfinite(scale) || !(scale > 0.0)) return 0;
    double font_px = font_size * scale;
    if (!isfinite(font_px) || !(font_px > 0.0)) return 0;
    if (font_px > ZIV_CORETEXT_MAX_FONT_PX) font_px = ZIV_CORETEXT_MAX_FONT_PX;
    *out_font_px = font_px;
    return 1;
}

static void ZivFillFontMetrics(CTFontRef font, double scale, ZivCoreTextMetrics *out) {
    const double ascent = (double)CTFontGetAscent(font);
    const double descent = (double)CTFontGetDescent(font);
    const double leading = (double)CTFontGetLeading(font);
    out->ascent = ZivFiniteNonNegative(ascent / scale);
    out->descent = ZivFiniteNonNegative(descent / scale);
    out->line_height = ZivFiniteNonNegative((ascent + descent + leading) / scale);
    out->height = out->line_height;
}

static int ZivEnsureScratch(ZivCoreTextEngine *engine, size_t needed) {
    if (needed <= engine->mask_capacity) return 1;
    uint8_t *grown = (uint8_t *)realloc(engine->mask_data, needed);
    if (grown == NULL) return 0;
    engine->mask_data = grown;
    engine->mask_capacity = needed;
    return 1;
}

static CFStringRef ZivCreateString(const char *text, size_t text_len) {
    if (text_len == 0) return NULL;
    if (text == NULL) return NULL;
    if (text_len > (size_t)LONG_MAX) return NULL;
    return CFStringCreateWithBytes(kCFAllocatorDefault,
                                   (const UInt8 *)text,
                                   (CFIndex)text_len,
                                   kCFStringEncodingUTF8,
                                   false);
}

static CTLineRef ZivCreateLine(CFStringRef string, CTFontRef font) {
    if (string == NULL || font == NULL) return NULL;
    const void *keys[1] = { kCTFontAttributeName };
    const void *values[1] = { font };
    CFDictionaryRef attributes = CFDictionaryCreate(kCFAllocatorDefault,
                                                    keys,
                                                    values,
                                                    1,
                                                    &kCFTypeDictionaryKeyCallBacks,
                                                    &kCFTypeDictionaryValueCallBacks);
    if (attributes == NULL) return NULL;
    CFAttributedStringRef attributed = CFAttributedStringCreate(kCFAllocatorDefault, string, attributes);
    CFRelease(attributes);
    if (attributed == NULL) return NULL;
    CTLineRef line = CTLineCreateWithAttributedString(attributed);
    CFRelease(attributed);
    return line;
}

static int ZivMeasureInternal(const ZivCoreTextEngine *engine,
                              const char *text,
                              size_t text_len,
                              double font_size,
                              double scale,
                              ZivCoreTextMetrics *out_metrics) {
    ZivZeroMetrics(out_metrics);
    if (engine == NULL || out_metrics == NULL) return 0;

    double font_px = 0.0;
    if (!ZivPhysicalFontSize(font_size, scale, &font_px)) return 0;

    CTFontRef font = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, (CGFloat)font_px, NULL);
    if (font == NULL) return 0;
    ZivFillFontMetrics(font, scale, out_metrics);

    // Empty text, missing bytes and malformed UTF-8 all measure zero width
    // while retaining valid line metrics.
    if (text != NULL && text_len > 0) {
        CFStringRef string = ZivCreateString(text, text_len);
        if (string != NULL) {
            CTLineRef line = ZivCreateLine(string, font);
            CFRelease(string);
            if (line != NULL) {
                const double width_px = (double)CTLineGetTypographicBounds(line, NULL, NULL, NULL);
                out_metrics->width = ZivFiniteNonNegative(width_px / scale);
                CFRelease(line);
            }
        }
    }

    CFRelease(font);
    return 1;
}

static int ZivRasterizeInternal(ZivCoreTextEngine *engine,
                                const char *text,
                                size_t text_len,
                                double logical_x,
                                double logical_y,
                                double font_size,
                                double scale,
                                int32_t clip_x0,
                                int32_t clip_y0,
                                int32_t clip_x1,
                                int32_t clip_y1,
                                ZivCoreTextMask *out_mask) {
    ZivZeroMask(out_mask);
    if (engine == NULL || out_mask == NULL) return 0;
    if (text == NULL && text_len > 0) return 0;
    if (clip_x0 >= clip_x1 || clip_y0 >= clip_y1) return 1;
    if (text_len == 0 || text == NULL) return 1;
    if (!isfinite(logical_x) || !isfinite(logical_y)) return 1;

    double font_px = 0.0;
    if (!ZivPhysicalFontSize(font_size, scale, &font_px)) return 0;

    int result = 0;
    int32_t mask_x = 0;
    int32_t mask_y = 0;
    int32_t mask_w = 0;
    int32_t mask_h = 0;

    CTFontRef font = NULL;
    CFStringRef string = NULL;
    CTLineRef line = NULL;
    CGContextRef context = NULL;

    font = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, (CGFloat)font_px, NULL);
    if (font == NULL) goto cleanup;

    // Invalid UTF-8 draws nothing but is not a fatal error.
    string = ZivCreateString(text, text_len);
    if (string == NULL) {
        result = 1;
        goto cleanup;
    }

    line = ZivCreateLine(string, font);
    if (line == NULL) {
        result = 0;
        goto cleanup;
    }

    const CGRect bounds = CTLineGetBoundsWithOptions(line, kCTLineBoundsUseGlyphPathBounds);
    const double bound_x = (double)bounds.origin.x;
    const double bound_y = (double)bounds.origin.y;
    const double bound_w = (double)bounds.size.width;
    const double bound_h = (double)bounds.size.height;
    if (!isfinite(bound_x) || !isfinite(bound_y) || !isfinite(bound_w) || !isfinite(bound_h) ||
        !(bound_w > 0.0) || !(bound_h > 0.0)) {
        // Whitespace and empty outlines have no ink to rasterize.
        result = 1;
        goto cleanup;
    }

    const double physical_x = logical_x * scale;
    const double baseline_y = logical_y * scale + (double)CTFontGetAscent(font);
    if (!isfinite(physical_x) || !isfinite(baseline_y)) {
        result = 1;
        goto cleanup;
    }

    const double pad = ZIV_CORETEXT_GLYPH_PAD_PX;
    const double raw_left = floor(physical_x + bound_x - pad);
    const double raw_right = ceil(physical_x + bound_x + bound_w + pad);
    const double raw_top = floor(baseline_y - (bound_y + bound_h) - pad);
    const double raw_bottom = ceil(baseline_y - bound_y + pad);
    if (!isfinite(raw_left) || !isfinite(raw_right) || !isfinite(raw_top) || !isfinite(raw_bottom)) {
        result = 1;
        goto cleanup;
    }

    const double left = fmax(raw_left, (double)clip_x0);
    const double right = fmin(raw_right, (double)clip_x1);
    const double top = fmax(raw_top, (double)clip_y0);
    const double bottom = fmin(raw_bottom, (double)clip_y1);
    if (!(right > left) || !(bottom > top)) {
        result = 1;
        goto cleanup;
    }

    const double width_d = right - left;
    const double height_d = bottom - top;
    if (width_d > (double)INT32_MAX || height_d > (double)INT32_MAX) {
        result = 0;
        goto cleanup;
    }
    mask_x = (int32_t)left;
    mask_y = (int32_t)top;
    mask_w = (int32_t)width_d;
    mask_h = (int32_t)height_d;
    if (mask_w <= 0 || mask_h <= 0) {
        mask_x = 0;
        mask_y = 0;
        mask_w = 0;
        mask_h = 0;
        result = 1;
        goto cleanup;
    }

    const size_t pixel_width = (size_t)mask_w;
    const size_t pixel_height = (size_t)mask_h;
    if (pixel_width > SIZE_MAX / pixel_height) {
        result = 0;
        goto cleanup;
    }
    const size_t needed = pixel_width * pixel_height;
    if (!ZivEnsureScratch(engine, needed)) {
        result = 0;
        goto cleanup;
    }
    memset(engine->mask_data, 0, needed);

    context = CGBitmapContextCreate(engine->mask_data,
                                    pixel_width,
                                    pixel_height,
                                    8,
                                    pixel_width,
                                    NULL,
                                    (CGBitmapInfo)kCGImageAlphaOnly);
    if (context == NULL) {
        result = 0;
        goto cleanup;
    }

    CGContextSetShouldAntialias(context, true);
    CGContextSetShouldSmoothFonts(context, false);
    CGContextSetAllowsFontSmoothing(context, false);
    CGContextSetAllowsAntialiasing(context, true);
    CGContextSetTextDrawingMode(context, kCGTextFill);

    // Build a top-left-origin, y-down user space over the mask and flip glyph
    // outlines upright with the text matrix.
    CGContextTranslateCTM(context, 0.0, (CGFloat)pixel_height);
    CGContextScaleCTM(context, 1.0, -1.0);
    CGContextSetTextMatrix(context, CGAffineTransformMakeScale(1.0, -1.0));
    CGContextSetTextPosition(context,
                             (CGFloat)(physical_x - (double)mask_x),
                             (CGFloat)(baseline_y - (double)mask_y));
    CTLineDraw(line, context);
    CGContextFlush(context);

    result = 1;

cleanup:
    if (context != NULL) CGContextRelease(context);
    if (line != NULL) CFRelease(line);
    if (string != NULL) CFRelease(string);
    if (font != NULL) CFRelease(font);

    if (result == 1 && mask_w > 0 && mask_h > 0 && engine->mask_data != NULL) {
        out_mask->pixels = engine->mask_data;
        out_mask->x = mask_x;
        out_mask->y = mask_y;
        out_mask->width = mask_w;
        out_mask->height = mask_h;
    } else {
        ZivZeroMask(out_mask);
    }
    return result;
}

ZivCoreTextEngine *ziv_coretext_engine_create(void) {
    @autoreleasepool {
        return (ZivCoreTextEngine *)calloc(1, sizeof(ZivCoreTextEngine));
    }
}

void ziv_coretext_engine_destroy(ZivCoreTextEngine *engine) {
    if (engine == NULL) return;
    @autoreleasepool {
        free(engine->mask_data);
        engine->mask_data = NULL;
        engine->mask_capacity = 0;
        free(engine);
    }
}

int ziv_coretext_measure(const ZivCoreTextEngine *engine,
                         const char *text,
                         size_t text_len,
                         double font_size,
                         double scale,
                         ZivCoreTextMetrics *out_metrics) {
    @autoreleasepool {
        return ZivMeasureInternal(engine, text, text_len, font_size, scale, out_metrics);
    }
}

int ziv_coretext_line_metrics(const ZivCoreTextEngine *engine,
                              double font_size,
                              double scale,
                              ZivCoreTextMetrics *out_metrics) {
    @autoreleasepool {
        return ZivMeasureInternal(engine, NULL, 0, font_size, scale, out_metrics);
    }
}

int ziv_coretext_rasterize(ZivCoreTextEngine *engine,
                           const char *text,
                           size_t text_len,
                           double logical_x,
                           double logical_y,
                           double logical_size,
                           double scale,
                           int32_t clip_x0,
                           int32_t clip_y0,
                           int32_t clip_x1,
                           int32_t clip_y1,
                           ZivCoreTextMask *out_mask) {
    @autoreleasepool {
        return ZivRasterizeInternal(engine,
                                    text,
                                    text_len,
                                    logical_x,
                                    logical_y,
                                    logical_size,
                                    scale,
                                    clip_x0,
                                    clip_y0,
                                    clip_x1,
                                    clip_y1,
                                    out_mask);
    }
}
