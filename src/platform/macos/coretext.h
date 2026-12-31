#ifndef ZIV_MACOS_CORETEXT_H
#define ZIV_MACOS_CORETEXT_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * Opaque CoreText service handle. All functions are main-thread only. The
 * handle owns its CoreText/CoreGraphics temporaries per call and one reusable
 * 8-bit coverage mask scratch buffer; `ziv_coretext_engine_destroy` releases
 * everything. Fonts are system fonts (with CoreText cascade fallback for CJK
 * and other scripts); no font files are loaded.
 */

typedef struct ZivCoreTextEngine ZivCoreTextEngine;

/*
 * Logical single-line metrics. `width` is the shaped line advance. `ascent`,
 * `descent` and `line_height` come from the system font at the requested
 * logical size and scale; `height` equals `line_height`.
 */
typedef struct ZivCoreTextMetrics {
    double width;
    double height;
    double ascent;
    double descent;
    double line_height;
} ZivCoreTextMetrics;

/*
 * Borrowed 8-bit coverage mask owned by the engine. `pixels` is valid until
 * the next `ziv_coretext_rasterize` call on the same engine or until
 * `ziv_coretext_engine_destroy`. `x`/`y` are the top-left pixel in the target
 * surface coordinate space and `width`/`height` are its extent. A zero width
 * or height means nothing is visible.
 */
typedef struct ZivCoreTextMask {
    const uint8_t *pixels;
    int32_t x;
    int32_t y;
    int32_t width;
    int32_t height;
} ZivCoreTextMask;

ZivCoreTextEngine *ziv_coretext_engine_create(void);
void ziv_coretext_engine_destroy(ZivCoreTextEngine *engine);

/*
 * Measures single-line UTF-8 text at logical `font_size` and device `scale`.
 * `text` is borrowed for the call and may be NULL when `text_len` is zero.
 * Returns 1 on success (including empty or malformed UTF-8, which measures
 * zero width with valid line metrics) and 0 for invalid arguments or internal
 * failure. `out_metrics` must be non-NULL.
 */
int ziv_coretext_measure(const ZivCoreTextEngine *engine,
                         const char *text,
                         size_t text_len,
                         double font_size,
                         double scale,
                         ZivCoreTextMetrics *out_metrics);

/*
 * Returns line metrics with zero width for `font_size` and `scale`, matching
 * `ziv_coretext_measure` on empty text. Returns 1 on success, 0 on invalid
 * arguments or internal failure.
 */
int ziv_coretext_line_metrics(const ZivCoreTextEngine *engine,
                              double font_size,
                              double scale,
                              ZivCoreTextMetrics *out_metrics);

/*
 * Rasterizes UTF-8 text coverage into the engine's reusable mask, clipped to
 * the half-open physical pixel box [clip_x0, clip_x1) x [clip_y0, clip_y1).
 * The caller is responsible for intersecting that box with the target surface
 * and the logical clip converted to physical pixels.
 *
 * `logical_x`/`logical_y` place the top-left of the line box in logical
 * coordinates; `logical_y + ascent` is the baseline. `logical_size` is the
 * logical font size and `scale` is device pixels per logical unit. Glyphs are
 * rendered with grayscale antialiasing and no font smoothing.
 *
 * Returns 1 on success; on success `out_mask` may describe an empty mask.
 * Returns 0 for invalid arguments, allocation failure or context failure.
 * On failure `out_mask` is reset to empty. The returned mask aliases the
 * engine's scratch buffer and is invalidated by the next rasterize call or
 * destroy. The engine is not reentrant.
 */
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
                           ZivCoreTextMask *out_mask);

#ifdef __cplusplus
}
#endif

#endif /* ZIV_MACOS_CORETEXT_H */
