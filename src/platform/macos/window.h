#ifndef ZIV_MACOS_WINDOW_H
#define ZIV_MACOS_WINDOW_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ZivMacWindow ZivMacWindow;

/* Event kinds. All coordinates are in logical points with a top-left origin. */
#define ZIV_MAC_EVENT_CLOSE 1
#define ZIV_MAC_EVENT_RESIZE 2
#define ZIV_MAC_EVENT_SCALE 3
#define ZIV_MAC_EVENT_POINTER_MOVE 4
#define ZIV_MAC_EVENT_POINTER_DOWN 5
#define ZIV_MAC_EVENT_POINTER_UP 6
#define ZIV_MAC_EVENT_POINTER_CANCEL 7
#define ZIV_MAC_EVENT_SCROLL 8
#define ZIV_MAC_EVENT_KEY_DOWN 9
#define ZIV_MAC_EVENT_KEY_UP 10
#define ZIV_MAC_EVENT_TEXT 11
#define ZIV_MAC_EVENT_COMPOSITION 12

/* Modifier bit mask for event.modifiers. */
#define ZIV_MAC_MODIFIER_SHIFT 1
#define ZIV_MAC_MODIFIER_CONTROL 2
#define ZIV_MAC_MODIFIER_OPTION 4
#define ZIV_MAC_MODIFIER_COMMAND 8

/* Pointer button values for event.button. */
#define ZIV_MAC_BUTTON_PRIMARY 0
#define ZIV_MAC_BUTTON_SECONDARY 1
#define ZIV_MAC_BUTTON_MIDDLE 2
#define ZIV_MAC_BUTTON_OTHER 3

/* Composition phases for event.phase. */
#define ZIV_MAC_COMPOSITION_START 1
#define ZIV_MAC_COMPOSITION_UPDATE 2
#define ZIV_MAC_COMPOSITION_COMMIT 3
#define ZIV_MAC_COMPOSITION_CANCEL 4

/*
 * Native event passed by value. `text` is a borrowed UTF-8 slice valid only
 * for the duration of the callback; copy it to retain it. `kind` selects which
 * fields are meaningful:
 * - RESIZE/SCALE: width, height (points), pixel_width, pixel_height, scale.
 * - POINTER_*: x, y, button, modifiers.
 * - SCROLL: x, y, delta_x, delta_y, modifiers.
 * - KEY_*: key_code (macOS virtual key code), modifiers, repeat; on key down
 *   text/text_len may carry the committed UTF-8 characters.
 * - TEXT: text/text_len; COMPOSITION: phase, text/text_len.
 * - CLOSE: no additional fields.
 */
typedef struct ZivMacEvent {
    uint32_t kind;
    uint32_t modifiers;
    uint32_t button;
    uint32_t key_code;
    uint32_t repeat;
    uint32_t pixel_width;
    uint32_t pixel_height;
    uint32_t phase;
    double x;
    double y;
    double width;
    double height;
    double delta_x;
    double delta_y;
    double scale;
    const char *text;
    size_t text_len;
} ZivMacEvent;

typedef void (*ZivMacEventFn)(void *context, const ZivMacEvent *event);

/*
 * All functions must be called on the main thread. `create` initializes the
 * application and creates a regular resizable window; it returns NULL with a
 * description available from `ziv_mac_window_last_error` on failure.
 * `run` blocks in the native event loop until the window closes or `stop` is
 * called. `frame` returns a writable RGBA8888 top-left pixel buffer owned by
 * the window; its pointer is invalidated by resize or `destroy`. Write the
 * whole frame, then call `present` to request a redraw.
 */
ZivMacWindow *ziv_mac_window_create(
    const char *title,
    uint32_t width_points,
    uint32_t height_points,
    void *context,
    ZivMacEventFn on_event);
void ziv_mac_window_destroy(ZivMacWindow *window);
void ziv_mac_window_run(ZivMacWindow *window);
void ziv_mac_window_stop(ZivMacWindow *window);
uint8_t *ziv_mac_window_frame(
    ZivMacWindow *window,
    uint32_t *out_pixel_width,
    uint32_t *out_pixel_height,
    uint32_t *out_stride,
    float *out_scale);
void ziv_mac_window_present(ZivMacWindow *window);
void ziv_mac_window_set_title(ZivMacWindow *window, const char *title);
const char *ziv_mac_window_last_error(void);

/*
 * Main-thread general-pasteboard helpers used by the example's clipboard
 * callbacks. `read` copies up to `capacity` UTF-8 bytes into `buffer` and
 * returns the number of bytes copied (0 when unavailable or empty); output may
 * be truncated. `write` replaces the pasteboard string with `text` (empty or
 * NULL clears it). Returned/copied text is owned by the caller's buffer.
 */
size_t ziv_mac_clipboard_read(char *buffer, size_t capacity);
void ziv_mac_clipboard_write(const char *text, size_t length);

#ifdef __cplusplus
}
#endif

#endif
