//! macOS window adapter over the frozen C contract in `platform/macos/window.h`.
//!
//! The native `Window` methods are macOS-only and require the C implementation
//! to be linked. The pure event-conversion helpers and their tests do not call
//! into the native library and can be compiled and tested on any host.
//!
//! Ownership and lifetimes:
//! - `EventSink` is caller-owned storage. The pointer passed to `Window.create`
//!   is stored by the native window as its callback context and must outlive
//!   every callback and the `Window` itself. The native layer does not copy it.
//! - The native context is the caller-owned `*EventSink`, not `*Window`, so a
//!   `Window` may be moved by value before `destroy`. Only the current copy may
//!   be used after a move, and `destroy` must be called exactly once on it.
//! - `Window.destroy` releases the native window and resets the handle, so a
//!   second `destroy` is a no-op and every other method becomes a safe no-op
//!   (`frame` returns `null`).
//! - Callbacks run synchronously on the main thread from inside `run`. They may
//!   call `stop`, `frame`, `present` and `setTitle` on the owning `Window`, but
//!   must not call `destroy`, `create` or `run` reentrantly and must not copy
//!   the `Window` value.
//! - Text slices in `input.TextEvent` and `input.CompositionEvent` borrow the
//!   native event buffer and are valid only for the duration of the callback.
//!   Copy them to retain them beyond the callback.
//! - `Frame.pixels` borrows storage owned by the native window until the next
//!   resize or `destroy`; callers must not retain it across those operations.

const std = @import("std");
const input = @import("../input.zig");

/// Opaque native window handle from `window.h`.
const CWindow = opaque {};

/// Mirrors `ZivMacEvent` in `platform/macos/window.h`. The layout must match the
/// C struct; it is only read inside the native event bridge.
const CEvent = extern struct {
    kind: u32,
    modifiers: u32,
    button: u32,
    key_code: u32,
    repeat: u32,
    pixel_width: u32,
    pixel_height: u32,
    phase: u32,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    delta_x: f64,
    delta_y: f64,
    scale: f64,
    text: ?[*]const u8,
    text_len: usize,
};

const CEventFn = *const fn (context: ?*anyopaque, event: *const CEvent) callconv(.c) void;

/// Native event kinds (`ZIV_MAC_EVENT_*`).
const event_close: u32 = 1;
const event_resize: u32 = 2;
const event_scale: u32 = 3;
const event_pointer_move: u32 = 4;
const event_pointer_down: u32 = 5;
const event_pointer_up: u32 = 6;
const event_pointer_cancel: u32 = 7;
const event_scroll: u32 = 8;
const event_key_down: u32 = 9;
const event_key_up: u32 = 10;
const event_text: u32 = 11;
const event_composition: u32 = 12;

/// Native modifier bits (`ZIV_MAC_MODIFIER_*`).
const modifier_shift: u32 = 1;
const modifier_control: u32 = 2;
const modifier_option: u32 = 4;
const modifier_command: u32 = 8;

/// Native pointer button values (`ZIV_MAC_BUTTON_*`).
const button_primary: u32 = 0;
const button_secondary: u32 = 1;
const button_middle: u32 = 2;
const button_other: u32 = 3;

/// Native composition phases (`ZIV_MAC_COMPOSITION_*`).
const composition_start: u32 = 1;
const composition_update: u32 = 2;
const composition_commit: u32 = 3;
const composition_cancel: u32 = 4;

/// Explicit declarations mirroring `platform/macos/window.h`. Keeping these
/// separate from `@cImport` lets pure tests build without the SDK headers and
/// without resolving the native symbols unless a `Window` method is used.
const native = struct {
    extern "c" fn ziv_mac_window_create(
        title: [*:0]const u8,
        width_points: u32,
        height_points: u32,
        context: ?*anyopaque,
        on_event: CEventFn,
    ) ?*CWindow;
    extern "c" fn ziv_mac_window_destroy(window: ?*CWindow) void;
    extern "c" fn ziv_mac_window_run(window: ?*CWindow) void;
    extern "c" fn ziv_mac_window_stop(window: ?*CWindow) void;
    extern "c" fn ziv_mac_window_frame(
        window: ?*CWindow,
        out_pixel_width: *u32,
        out_pixel_height: *u32,
        out_stride: *u32,
        out_scale: *f32,
    ) ?[*]u8;
    extern "c" fn ziv_mac_window_present(window: ?*CWindow) void;
    extern "c" fn ziv_mac_window_set_title(window: ?*CWindow, title: [*:0]const u8) void;
    extern "c" fn ziv_mac_window_last_error() ?[*:0]const u8;
    extern "c" fn ziv_mac_clipboard_read(buffer: ?[*]u8, capacity: usize) usize;
    extern "c" fn ziv_mac_clipboard_write(text: ?[*]const u8, length: usize) void;
};

/// Logical and pixel dimensions reported by a native resize event.
pub const Resize = struct {
    /// Logical width in points; never negative or non-finite.
    width: f32,
    /// Logical height in points; never negative or non-finite.
    height: f32,
    pixel_width: u32,
    pixel_height: u32,
    /// Backing scale factor; always finite and positive.
    scale: f32,
};

/// Event delivered to the caller-supplied `EventSink`.
pub const Event = union(enum) {
    close,
    resize: Resize,
    /// Backing scale change; always finite and positive.
    scale: f32,
    input: input.Event,
};

/// Caller-owned callback target. `context` is passed through unchanged and is
/// typically a pointer to the application state that owns this sink. The sink
/// must outlive every callback and the `Window`.
pub const EventSink = struct {
    context: ?*anyopaque = null,
    callback: *const fn (context: ?*anyopaque, event: Event) void,
};

pub const CreateError = error{CreateFailed};

/// Borrowed description of the window's writable RGBA8888 frame.
pub const Frame = struct {
    /// Top-left origin pixels. Borrowed until the native window resizes or is
    /// destroyed; do not retain across those operations.
    pixels: []u8,
    width: u32,
    height: u32,
    /// Bytes per row; at least `width * 4`.
    stride: u32,
    /// Backing scale factor; always finite and positive.
    scale: f32,
};

/// Move-safe handle to a native window.
///
/// The native window stores the caller's `*EventSink` as its context, never a
/// pointer to this struct. A `Window` may therefore be moved by value before
/// `destroy` as long as the old copy is not used afterwards. `destroy` resets
/// the handle, making repeated `destroy` calls and post-destroy method calls
/// safe no-ops.
pub const Window = struct {
    handle: ?*CWindow = null,

    /// Creates a native window and registers `sink` for events. On failure
    /// returns `error.CreateFailed`; details are available from `lastError`.
    /// `sink` must remain at a stable address until after `destroy`.
    pub fn create(title: [:0]const u8, width: u32, height: u32, sink: *EventSink) CreateError!Window {
        const handle = native.ziv_mac_window_create(
            title.ptr,
            width,
            height,
            @ptrCast(sink),
            onNativeEvent,
        ) orelse return error.CreateFailed;
        return .{ .handle = handle };
    }

    /// Destroys the native window and clears the handle. Safe to call on an
    /// already-destroyed or zero-initialized `Window`. Must be called on the
    /// main thread and outside a callback.
    pub fn destroy(self: *Window) void {
        if (self.handle) |handle| {
            native.ziv_mac_window_destroy(handle);
            self.handle = null;
        }
    }

    /// Blocks in the native event loop until the window closes or `stop` is
    /// called. Callbacks are invoked synchronously on the main thread. A no-op
    /// after `destroy`.
    pub fn run(self: *Window) void {
        if (self.handle) |handle| native.ziv_mac_window_run(handle);
    }

    /// Requests that `run` exit. Must be called on the main thread, typically
    /// from a callback; a no-op after `destroy`.
    pub fn stop(self: *Window) void {
        if (self.handle) |handle| native.ziv_mac_window_stop(handle);
    }

    /// Returns the current writable frame, or `null` when destroyed, when the
    /// native window has no drawable, or when the reported dimensions or
    /// stride are invalid or overflow. `Frame.pixels` is borrowed until the
    /// next resize or `destroy`.
    pub fn frame(self: *Window) ?Frame {
        const handle = self.handle orelse return null;
        var pixel_width: u32 = 0;
        var pixel_height: u32 = 0;
        var stride: u32 = 0;
        var scale: f32 = 1;
        const pixels = native.ziv_mac_window_frame(
            handle,
            &pixel_width,
            &pixel_height,
            &stride,
            &scale,
        );
        return frameFromNative(pixels, pixel_width, pixel_height, stride, scale);
    }

    /// Requests a redraw after the frame has been written. A no-op after
    /// `destroy`.
    pub fn present(self: *Window) void {
        if (self.handle) |handle| native.ziv_mac_window_present(handle);
    }

    /// Updates the window title. `title` is only read during this call. A
    /// no-op after `destroy`.
    pub fn setTitle(self: *Window, title: [:0]const u8) void {
        if (self.handle) |handle| native.ziv_mac_window_set_title(handle, title.ptr);
    }

    /// Returns the most recent native error description, or `""` when none is
    /// available. The returned slice is borrowed from the native library.
    pub fn lastError() []const u8 {
        const message = native.ziv_mac_window_last_error() orelse return "";
        return std.mem.span(message);
    }
};

/// Reads the main-thread general pasteboard UTF-8 string into `buffer`,
/// truncating to its length. Returns the borrowed copied slice or null when
/// empty/unavailable. No allocation is performed by this wrapper.
pub fn clipboardRead(buffer: []u8) ?[]const u8 {
    if (buffer.len == 0) return null;
    const length = native.ziv_mac_clipboard_read(buffer.ptr, buffer.len);
    if (length == 0) return null;
    return buffer[0..@min(length, buffer.len)];
}

/// Replaces the main-thread general pasteboard string with borrowed UTF-8
/// `text`. The native side copies during the call.
pub fn clipboardWrite(text: []const u8) void {
    if (text.len == 0) {
        native.ziv_mac_clipboard_write(null, 0);
        return;
    }
    native.ziv_mac_clipboard_write(text.ptr, text.len);
}

/// Native event callback bridge. The native context is always the caller-owned
/// `*EventSink`, never `*Window`, so moving a `Window` cannot leave a stale
/// pointer here.
fn onNativeEvent(context: ?*anyopaque, event: *const CEvent) callconv(.c) void {
    const sink: *EventSink = @ptrCast(@alignCast(context orelse return));
    const converted = convertEvent(event) orelse return;
    sink.callback(sink.context, converted);
}

/// Converts one native event. Returns `null` for unknown kinds, invalid
/// composition phases, unknown pointer buttons combined with invalid data, and
/// key events whose key code and text yield no valid key.
fn convertEvent(event: *const CEvent) ?Event {
    return switch (event.kind) {
        event_close => .close,
        event_resize => .{ .resize = resizeFromNative(event) },
        event_scale => .{ .scale = sanitizeScale(event.scale) },
        event_pointer_move => pointerEvent(event, .move),
        event_pointer_down => pointerEvent(event, .down),
        event_pointer_up => pointerEvent(event, .up),
        event_pointer_cancel => pointerEvent(event, .cancel),
        event_scroll => .{ .input = .{ .scroll = .{
            .position = pointFromNative(event.x, event.y),
            .delta = pointFromNative(event.delta_x, event.delta_y),
        } } },
        event_key_down => keyEvent(event, .down),
        event_key_up => keyEvent(event, .up),
        event_text => .{ .input = .{ .text = .{
            .text = textFromNative(event.text, event.text_len),
        } } },
        event_composition => compositionEvent(event),
        else => null,
    };
}

fn resizeFromNative(event: *const CEvent) Resize {
    return .{
        .width = nonNegativeOrZero(event.width),
        .height = nonNegativeOrZero(event.height),
        .pixel_width = event.pixel_width,
        .pixel_height = event.pixel_height,
        .scale = sanitizeScale(event.scale),
    };
}

fn pointerEvent(event: *const CEvent, phase: input.PointerPhase) Event {
    return .{ .input = .{ .pointer = .{
        .phase = phase,
        .position = pointFromNative(event.x, event.y),
        .button = mapButton(event.button),
    } } };
}

fn keyEvent(event: *const CEvent, phase: input.KeyPhase) ?Event {
    const key = mapKey(event.key_code, event.text, event.text_len) orelse return null;
    return .{ .input = .{ .key = .{
        .phase = phase,
        .key = key,
        .modifiers = mapModifiers(event.modifiers),
        .repeat = event.repeat != 0,
    } } };
}

fn compositionEvent(event: *const CEvent) ?Event {
    const phase = mapCompositionPhase(event.phase) orelse return null;
    return .{ .input = .{ .composition = .{
        .phase = phase,
        .text = textFromNative(event.text, event.text_len),
        .selection_start = null,
        .selection_end = null,
    } } };
}

fn mapButton(button: u32) ?input.PointerButton {
    return switch (button) {
        button_primary => .primary,
        button_secondary => .secondary,
        button_middle => .middle,
        button_other => .other,
        else => null,
    };
}

fn mapModifiers(mask: u32) input.Modifiers {
    return .{
        .shift = (mask & modifier_shift) != 0,
        .control = (mask & modifier_control) != 0,
        .alt = (mask & modifier_option) != 0,
        .meta = (mask & modifier_command) != 0,
    };
}

fn mapCompositionPhase(phase: u32) ?input.CompositionPhase {
    return switch (phase) {
        composition_start => .start,
        composition_update => .update,
        composition_commit => .commit,
        composition_cancel => .cancel,
        else => null,
    };
}

/// Maps macOS virtual key codes to named input keys.
fn mapNamedKey(key_code: u32) ?input.NamedKey {
    return switch (key_code) {
        48 => .tab,
        36, 76 => .enter,
        49 => .space,
        53 => .escape,
        51 => .backspace,
        117 => .delete,
        115 => .home,
        119 => .end,
        116 => .page_up,
        121 => .page_down,
        123 => .left,
        124 => .right,
        125 => .down,
        126 => .up,
        else => null,
    };
}

/// Maps ANSI letter and number virtual key codes to base characters. Used only
/// when the native event carries no text, such as key-up events; shifted and
/// alternate characters are taken from `text` instead of guessed here.
fn mapAnsiCharacter(key_code: u32) ?u21 {
    return switch (key_code) {
        0 => 'a',
        1 => 's',
        2 => 'd',
        3 => 'f',
        4 => 'h',
        5 => 'g',
        6 => 'z',
        7 => 'x',
        8 => 'c',
        9 => 'v',
        11 => 'b',
        12 => 'q',
        13 => 'w',
        14 => 'e',
        15 => 'r',
        16 => 'y',
        17 => 't',
        18 => '1',
        19 => '2',
        20 => '3',
        21 => '4',
        22 => '6',
        23 => '5',
        25 => '9',
        26 => '7',
        28 => '8',
        29 => '0',
        31 => 'o',
        32 => 'u',
        34 => 'i',
        35 => 'p',
        37 => 'l',
        38 => 'j',
        40 => 'k',
        45 => 'n',
        46 => 'm',
        else => null,
    };
}

/// Resolves a key from its virtual key code and optional committed text. Named
/// keys win, then the first valid UTF-8 codepoint in `text`, then an ANSI base
/// character fallback for key-up events. Returns `null` when nothing valid can
/// be produced so callers can skip the event.
fn mapKey(key_code: u32, text: ?[*]const u8, text_len: usize) ?input.Key {
    if (mapNamedKey(key_code)) |named| return .{ .named = named };
    if (firstCodepoint(text, text_len)) |codepoint| return .{ .character = codepoint };
    if (mapAnsiCharacter(key_code)) |character| return .{ .character = character };
    return null;
}

/// Decodes the first UTF-8 codepoint of the native text slice. Returns `null`
/// for missing, empty, truncated, invalid, overlong, surrogate or out-of-range
/// input, and for a leading NUL which carries no key character.
fn firstCodepoint(text: ?[*]const u8, text_len: usize) ?u21 {
    const ptr = text orelse return null;
    if (text_len == 0) return null;
    const bytes = ptr[0..text_len];
    const first = bytes[0];
    if (first == 0) return null;
    if (first < 0x80) return first;
    const sequence_len = std.unicode.utf8ByteSequenceLength(first) catch return null;
    if (bytes.len < sequence_len) return null;
    return std.unicode.utf8Decode(bytes[0..sequence_len]) catch return null;
}

fn textFromNative(text: ?[*]const u8, text_len: usize) []const u8 {
    const ptr = text orelse return "";
    if (text_len == 0) return "";
    return ptr[0..text_len];
}

fn pointFromNative(x: f64, y: f64) input.Point {
    return .{ .x = finiteOrZero(x), .y = finiteOrZero(y) };
}

/// Narrows a coordinate or delta to `f32`, replacing non-finite or
/// out-of-range values with zero. Negative finite values are preserved because
/// positions and deltas may legitimately be negative.
fn finiteOrZero(value: f64) f32 {
    if (!std.math.isFinite(value)) return 0;
    const narrowed: f32 = @floatCast(value);
    if (!std.math.isFinite(narrowed)) return 0;
    return narrowed;
}

/// Narrows a logical dimension to a non-negative finite `f32`.
fn nonNegativeOrZero(value: f64) f32 {
    const narrowed = finiteOrZero(value);
    if (narrowed < 0) return 0;
    return narrowed;
}

/// Sanitizes a native backing scale factor to a finite positive `f32`,
/// falling back to `1` for non-finite, non-positive or underflowing values.
fn sanitizeScale(value: f64) f32 {
    if (!std.math.isFinite(value) or value <= 0) return 1;
    const narrowed: f32 = @floatCast(value);
    if (!std.math.isFinite(narrowed) or narrowed <= 0) return 1;
    return narrowed;
}

fn sanitizeScale32(value: f32) f32 {
    if (!std.math.isFinite(value) or value <= 0) return 1;
    return value;
}

/// Validates native frame metadata and builds a borrowed pixel slice. Rejects
/// missing buffers, zero dimensions, strides smaller than `width * 4`, and
/// multiplications that overflow.
fn frameFromNative(
    pixels: ?[*]u8,
    pixel_width: u32,
    pixel_height: u32,
    stride: u32,
    scale: f32,
) ?Frame {
    const ptr = pixels orelse return null;
    if (pixel_width == 0 or pixel_height == 0) return null;
    const minimum_stride = std.math.mul(u32, pixel_width, 4) catch return null;
    if (stride < minimum_stride) return null;
    const byte_len = std.math.mul(usize, @as(usize, stride), @as(usize, pixel_height)) catch return null;
    return .{
        .pixels = ptr[0..byte_len],
        .width = pixel_width,
        .height = pixel_height,
        .stride = stride,
        .scale = sanitizeScale32(scale),
    };
}

const testing = std.testing;

fn emptyEvent(kind: u32) CEvent {
    return .{
        .kind = kind,
        .modifiers = 0,
        .button = 0,
        .key_code = 0,
        .repeat = 0,
        .pixel_width = 0,
        .pixel_height = 0,
        .phase = 0,
        .x = 0,
        .y = 0,
        .width = 0,
        .height = 0,
        .delta_x = 0,
        .delta_y = 0,
        .scale = 1,
        .text = null,
        .text_len = 0,
    };
}

test "modifier mask maps shift, control, alt and meta and ignores unknown bits" {
    try testing.expectEqual(input.Modifiers{}, mapModifiers(0));
    try testing.expectEqual(input.Modifiers{ .shift = true }, mapModifiers(modifier_shift));
    try testing.expectEqual(input.Modifiers{ .control = true }, mapModifiers(modifier_control));
    try testing.expectEqual(input.Modifiers{ .alt = true }, mapModifiers(modifier_option));
    try testing.expectEqual(input.Modifiers{ .meta = true }, mapModifiers(modifier_command));
    try testing.expectEqual(
        input.Modifiers{ .shift = true, .control = true },
        mapModifiers(modifier_shift | modifier_control),
    );
    try testing.expectEqual(
        input.Modifiers{ .alt = true, .meta = true },
        mapModifiers(modifier_option | modifier_command),
    );
    try testing.expectEqual(
        input.Modifiers{ .shift = true, .control = true, .alt = true, .meta = true },
        mapModifiers(0xFF),
    );
    try testing.expectEqual(input.Modifiers{}, mapModifiers(0xFFFF_FFF0));
}

test "named keys map from macOS virtual key codes" {
    const cases = [_]struct { code: u32, key: input.NamedKey }{
        .{ .code = 48, .key = .tab },
        .{ .code = 36, .key = .enter },
        .{ .code = 76, .key = .enter },
        .{ .code = 49, .key = .space },
        .{ .code = 53, .key = .escape },
        .{ .code = 51, .key = .backspace },
        .{ .code = 117, .key = .delete },
        .{ .code = 115, .key = .home },
        .{ .code = 119, .key = .end },
        .{ .code = 116, .key = .page_up },
        .{ .code = 121, .key = .page_down },
        .{ .code = 123, .key = .left },
        .{ .code = 124, .key = .right },
        .{ .code = 125, .key = .down },
        .{ .code = 126, .key = .up },
    };
    for (cases) |case| {
        try testing.expectEqual(@as(?input.NamedKey, case.key), mapNamedKey(case.code));
        const key = mapKey(case.code, null, 0) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(input.Key{ .named = case.key }, key);
    }
    // Named keys take precedence over any text carried with the event.
    try testing.expectEqual(
        input.Key{ .named = .enter },
        mapKey(36, "x", 1).?,
    );
    // Insert has no virtual key code assigned by this adapter.
    try testing.expect(mapNamedKey(114) == null);
}

test "character keys decode the first valid UTF-8 codepoint from text" {
    try testing.expectEqual(input.Key{ .character = 'a' }, mapKey(99, "abc", 3).?);
    try testing.expectEqual(input.Key{ .character = 0xE9 }, mapKey(99, "é", 2).?);
    const snowman = "☃x";
    try testing.expectEqual(input.Key{ .character = 0x2603 }, mapKey(99, snowman.ptr, snowman.len).?);
    const emoji = "😀!";
    try testing.expectEqual(input.Key{ .character = 0x1F600 }, mapKey(99, emoji.ptr, emoji.len).?);
    // Text wins over the ANSI fallback for the same key code.
    try testing.expectEqual(input.Key{ .character = 'A' }, mapKey(0, "A", 1).?);

    // Missing, empty, truncated and invalid text yields no invented codepoint.
    try testing.expect(firstCodepoint(null, 0) == null);
    try testing.expect(firstCodepoint("a", 0) == null);
    try testing.expect(firstCodepoint("\x00", 1) == null);
    try testing.expect(firstCodepoint("\xC3", 1) == null);
    try testing.expect(firstCodepoint("\x80", 1) == null);
    try testing.expect(firstCodepoint("\xC0\xAF", 2) == null);
    try testing.expect(firstCodepoint("\xED\xA0\x80", 3) == null);
    try testing.expect(firstCodepoint("\xF5\x80\x80\x80", 4) == null);
    try testing.expect(firstCodepoint("\xFF", 1) == null);
    // A non-ANSI key code with unusable text is skipped entirely.
    try testing.expect(mapKey(55, "\xFF", 1) == null);
    try testing.expect(mapKey(999, null, 0) == null);
}

test "ANSI fallback covers letter and number keys when text is absent" {
    const cases = [_]struct { code: u32, character: u21 }{
        .{ .code = 0, .character = 'a' },
        .{ .code = 1, .character = 's' },
        .{ .code = 2, .character = 'd' },
        .{ .code = 3, .character = 'f' },
        .{ .code = 4, .character = 'h' },
        .{ .code = 5, .character = 'g' },
        .{ .code = 6, .character = 'z' },
        .{ .code = 7, .character = 'x' },
        .{ .code = 8, .character = 'c' },
        .{ .code = 9, .character = 'v' },
        .{ .code = 11, .character = 'b' },
        .{ .code = 12, .character = 'q' },
        .{ .code = 13, .character = 'w' },
        .{ .code = 14, .character = 'e' },
        .{ .code = 15, .character = 'r' },
        .{ .code = 16, .character = 'y' },
        .{ .code = 17, .character = 't' },
        .{ .code = 18, .character = '1' },
        .{ .code = 19, .character = '2' },
        .{ .code = 20, .character = '3' },
        .{ .code = 21, .character = '4' },
        .{ .code = 22, .character = '6' },
        .{ .code = 23, .character = '5' },
        .{ .code = 25, .character = '9' },
        .{ .code = 26, .character = '7' },
        .{ .code = 28, .character = '8' },
        .{ .code = 29, .character = '0' },
        .{ .code = 31, .character = 'o' },
        .{ .code = 32, .character = 'u' },
        .{ .code = 34, .character = 'i' },
        .{ .code = 35, .character = 'p' },
        .{ .code = 37, .character = 'l' },
        .{ .code = 38, .character = 'j' },
        .{ .code = 40, .character = 'k' },
        .{ .code = 45, .character = 'n' },
        .{ .code = 46, .character = 'm' },
    };
    for (cases) |case| {
        try testing.expectEqual(input.Key{ .character = case.character }, mapKey(case.code, null, 0).?);
    }
    // Function and modifier key codes have no fallback character.
    try testing.expect(mapKey(122, null, 0) == null);
    try testing.expect(mapKey(54, null, 0) == null);
}

test "key events map phase, repeat, modifiers and skip unmappable keys" {
    var native_event = emptyEvent(event_key_down);
    native_event.key_code = 48;
    native_event.modifiers = modifier_shift | modifier_command;
    native_event.repeat = 1;
    const converted = convertEvent(&native_event) orelse return error.TestUnexpectedResult;
    switch (converted) {
        .input => |input_event| switch (input_event) {
            .key => |key| {
                try testing.expectEqual(input.KeyPhase.down, key.phase);
                try testing.expectEqual(input.Key{ .named = .tab }, key.key);
                try testing.expectEqual(input.Modifiers{ .shift = true, .meta = true }, key.modifiers);
                try testing.expect(key.repeat);
            },
            else => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }

    native_event.kind = event_key_up;
    native_event.repeat = 0;
    const key_up = convertEvent(&native_event) orelse return error.TestUnexpectedResult;
    switch (key_up) {
        .input => |input_event| switch (input_event) {
            .key => |key| {
                try testing.expectEqual(input.KeyPhase.up, key.phase);
                try testing.expectEqual(input.Key{ .named = .tab }, key.key);
                try testing.expect(!key.repeat);
            },
            else => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }

    // Unmappable key produces no adapter event, so the callback is skipped.
    native_event.key_code = 55;
    native_event.text = null;
    native_event.text_len = 0;
    try testing.expect(convertEvent(&native_event) == null);
}

test "pointer events map phases, positions and buttons" {
    const cases = [_]struct { kind: u32, phase: input.PointerPhase }{
        .{ .kind = event_pointer_move, .phase = .move },
        .{ .kind = event_pointer_down, .phase = .down },
        .{ .kind = event_pointer_up, .phase = .up },
        .{ .kind = event_pointer_cancel, .phase = .cancel },
    };
    const buttons = [_]struct { value: u32, button: ?input.PointerButton }{
        .{ .value = button_primary, .button = .primary },
        .{ .value = button_secondary, .button = .secondary },
        .{ .value = button_middle, .button = .middle },
        .{ .value = button_other, .button = .other },
        .{ .value = 99, .button = null },
    };
    for (cases) |case| {
        for (buttons) |entry| {
            var native_event = emptyEvent(case.kind);
            native_event.x = 12.5;
            native_event.y = -3.25;
            native_event.button = entry.value;
            native_event.modifiers = 0xFF;
            const converted = convertEvent(&native_event) orelse return error.TestUnexpectedResult;
            switch (converted) {
                .input => |input_event| switch (input_event) {
                    .pointer => |pointer| {
                        try testing.expectEqual(case.phase, pointer.phase);
                        try testing.expectEqual(input.Point{ .x = 12.5, .y = -3.25 }, pointer.position);
                        try testing.expectEqual(entry.button, pointer.button);
                    },
                    else => return error.TestUnexpectedResult,
                },
                else => return error.TestUnexpectedResult,
            }
        }
    }

    var invalid = emptyEvent(event_pointer_down);
    invalid.x = std.math.nan(f64);
    invalid.y = std.math.inf(f64);
    try testing.expectEqual(input.Point{ .x = 0, .y = 0 }, pointFromNative(invalid.x, invalid.y));
}

test "scroll events carry logical position and delta with finite fallback" {
    var native_event = emptyEvent(event_scroll);
    native_event.x = 100;
    native_event.y = 200.5;
    native_event.delta_x = -4.5;
    native_event.delta_y = 12;
    const converted = convertEvent(&native_event) orelse return error.TestUnexpectedResult;
    switch (converted) {
        .input => |input_event| switch (input_event) {
            .scroll => |scroll| {
                try testing.expectEqual(input.Point{ .x = 100, .y = 200.5 }, scroll.position);
                try testing.expectEqual(input.Point{ .x = -4.5, .y = 12 }, scroll.delta);
            },
            else => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }

    native_event.delta_x = -std.math.inf(f64);
    native_event.delta_y = std.math.nan(f64);
    const sanitized = convertEvent(&native_event) orelse return error.TestUnexpectedResult;
    switch (sanitized) {
        .input => |input_event| switch (input_event) {
            .scroll => |scroll| {
                try testing.expectEqual(input.Point{ .x = 0, .y = 0 }, scroll.delta);
            },
            else => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
}

test "text and composition events borrow the native slice" {
    const text = "héllo";
    var native_event = emptyEvent(event_text);
    native_event.text = text.ptr;
    native_event.text_len = text.len;
    const converted = convertEvent(&native_event) orelse return error.TestUnexpectedResult;
    switch (converted) {
        .input => |input_event| switch (input_event) {
            .text => |text_event| {
                try testing.expectEqualStrings(text, text_event.text);
                try testing.expectEqual(@intFromPtr(text.ptr), @intFromPtr(text_event.text.ptr));
            },
            else => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }

    const phases = [_]struct { value: u32, phase: input.CompositionPhase }{
        .{ .value = composition_start, .phase = .start },
        .{ .value = composition_update, .phase = .update },
        .{ .value = composition_commit, .phase = .commit },
        .{ .value = composition_cancel, .phase = .cancel },
    };
    const composed = "に";
    for (phases) |case| {
        var composition = emptyEvent(event_composition);
        composition.phase = case.value;
        composition.text = composed.ptr;
        composition.text_len = composed.len;
        const composition_converted = convertEvent(&composition) orelse return error.TestUnexpectedResult;
        switch (composition_converted) {
            .input => |input_event| switch (input_event) {
                .composition => |event| {
                    try testing.expectEqual(case.phase, event.phase);
                    try testing.expectEqualStrings(composed, event.text);
                    try testing.expectEqual(@intFromPtr(composed.ptr), @intFromPtr(event.text.ptr));
                    try testing.expect(event.selection_start == null);
                    try testing.expect(event.selection_end == null);
                },
                else => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
    }

    // Invalid phase and null/empty text are handled safely.
    var invalid = emptyEvent(event_composition);
    invalid.phase = 0;
    invalid.text = composed.ptr;
    invalid.text_len = composed.len;
    try testing.expect(convertEvent(&invalid) == null);
    invalid.phase = 99;
    try testing.expect(convertEvent(&invalid) == null);

    var empty_text = emptyEvent(event_text);
    try testing.expectEqualStrings("", textFromNative(null, 10));
    try testing.expectEqualStrings("", textFromNative(empty_text.text, 0));
    empty_text.text = null;
    empty_text.text_len = 0;
    const empty_converted = convertEvent(&empty_text) orelse return error.TestUnexpectedResult;
    switch (empty_converted) {
        .input => |input_event| switch (input_event) {
            .text => |event| try testing.expectEqualStrings("", event.text),
            else => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
}

test "resize and scale events sanitize non-finite, negative and underflowing values" {
    var native_event = emptyEvent(event_resize);
    native_event.width = 640.5;
    native_event.height = 480;
    native_event.pixel_width = 1280;
    native_event.pixel_height = 960;
    native_event.scale = 2;
    const converted = convertEvent(&native_event) orelse return error.TestUnexpectedResult;
    switch (converted) {
        .resize => |resize| {
            try testing.expectEqual(@as(f32, 640.5), resize.width);
            try testing.expectEqual(@as(f32, 480), resize.height);
            try testing.expectEqual(@as(u32, 1280), resize.pixel_width);
            try testing.expectEqual(@as(u32, 960), resize.pixel_height);
            try testing.expectEqual(@as(f32, 2), resize.scale);
        },
        else => return error.TestUnexpectedResult,
    }

    const bad_values = [_]f64{
        std.math.nan(f64),
        std.math.inf(f64),
        -std.math.inf(f64),
        -1,
        1e300,
    };
    for (bad_values) |bad| {
        var bad_resize = emptyEvent(event_resize);
        bad_resize.width = bad;
        bad_resize.height = bad;
        bad_resize.scale = bad;
        const bad_converted = convertEvent(&bad_resize) orelse return error.TestUnexpectedResult;
        switch (bad_converted) {
            .resize => |resize| {
                try testing.expectEqual(@as(f32, 0), resize.width);
                try testing.expectEqual(@as(f32, 0), resize.height);
                try testing.expectEqual(@as(f32, 1), resize.scale);
            },
            else => return error.TestUnexpectedResult,
        }
    }

    // Scale events fall back to 1 for invalid factors and keep valid ones.
    var scale_event = emptyEvent(event_scale);
    scale_event.scale = 3;
    switch (convertEvent(&scale_event) orelse return error.TestUnexpectedResult) {
        .scale => |scale| try testing.expectEqual(@as(f32, 3), scale),
        else => return error.TestUnexpectedResult,
    }
    for ([_]f64{
        std.math.nan(f64),
        std.math.inf(f64),
        0,
        -2,
        1e-300,
        1e300,
    }) |bad| {
        scale_event.scale = bad;
        switch (convertEvent(&scale_event) orelse return error.TestUnexpectedResult) {
            .scale => |scale| try testing.expectEqual(@as(f32, 1), scale),
            else => return error.TestUnexpectedResult,
        }
    }
    try testing.expectEqual(@as(f32, 1), sanitizeScale32(std.math.nan(f32)));
    try testing.expectEqual(@as(f32, 1), sanitizeScale32(0));
    try testing.expectEqual(@as(f32, 1), sanitizeScale32(-1));
    try testing.expectEqual(@as(f32, 1), sanitizeScale32(std.math.inf(f32)));
    try testing.expectEqual(@as(f32, 1.5), sanitizeScale32(1.5));
}

test "close events, unknown kinds and bridge callback dispatch" {
    var close_event = emptyEvent(event_close);
    try testing.expect(convertEvent(&close_event).? == .close);
    for ([_]u32{ 0, 13, 100 }) |kind| {
        var unknown = emptyEvent(kind);
        try testing.expect(convertEvent(&unknown) == null);
    }

    const Capture = struct {
        sink: EventSink,
        calls: usize = 0,
        last_kind: ?std.meta.Tag(Event) = null,
        last_phase: ?input.KeyPhase = null,

        fn init(self: *@This()) void {
            self.* = .{ .sink = .{ .context = self, .callback = onEvent } };
        }

        fn onEvent(context: ?*anyopaque, event: Event) void {
            const self: *@This() = @ptrCast(@alignCast(context orelse return));
            self.calls += 1;
            self.last_kind = std.meta.activeTag(event);
            switch (event) {
                .input => |input_event| switch (input_event) {
                    .key => |key| self.last_phase = key.phase,
                    else => {},
                },
                else => {},
            }
        }
    };

    var capture: Capture = undefined;
    capture.init();
    var native_event = emptyEvent(event_key_down);
    native_event.key_code = 49;
    onNativeEvent(@ptrCast(&capture.sink), &native_event);
    try testing.expectEqual(@as(usize, 1), capture.calls);
    try testing.expectEqual(@as(?std.meta.Tag(Event), .input), capture.last_kind);
    try testing.expectEqual(@as(?input.KeyPhase, .down), capture.last_phase);

    // Unknown kinds do not invoke the caller callback.
    var unknown = emptyEvent(77);
    onNativeEvent(@ptrCast(&capture.sink), &unknown);
    try testing.expectEqual(@as(usize, 1), capture.calls);

    // Unmappable key codes are skipped before the callback as well.
    native_event.key_code = 55;
    native_event.text = null;
    native_event.text_len = 0;
    onNativeEvent(@ptrCast(&capture.sink), &native_event);
    try testing.expectEqual(@as(usize, 1), capture.calls);

    // A null context is ignored defensively.
    onNativeEvent(null, &close_event);
}

test "frame validation rejects invalid metadata and guards overflow" {
    var buffer: [64]u8 = undefined;
    try testing.expect(frameFromNative(null, 2, 2, 8, 1) == null);
    try testing.expect(frameFromNative(&buffer, 0, 2, 8, 1) == null);
    try testing.expect(frameFromNative(&buffer, 2, 0, 8, 1) == null);
    // Stride smaller than width * 4 is invalid.
    try testing.expect(frameFromNative(&buffer, 2, 2, 7, 1) == null);
    // width * 4 overflows u32.
    try testing.expect(frameFromNative(&buffer, 0x4000_0000, 1, 0xFFFF_FFFF, 1) == null);
    // stride * height can only overflow usize on 32-bit targets; on 64-bit
    // every u32 * u32 product fits.
    if (@sizeOf(usize) == 4) {
        try testing.expect(frameFromNative(&buffer, 1, 0xFFFF_FFFF, 0xFFFF_FFFF, 1) == null);
    }

    const frame = frameFromNative(&buffer, 2, 2, 12, 2.5) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 24), frame.pixels.len);
    try testing.expectEqual(@intFromPtr(&buffer), @intFromPtr(frame.pixels.ptr));
    try testing.expectEqual(@as(u32, 2), frame.width);
    try testing.expectEqual(@as(u32, 2), frame.height);
    try testing.expectEqual(@as(u32, 12), frame.stride);
    try testing.expectEqual(@as(f32, 2.5), frame.scale);

    // A padded stride is preserved and the full stride * height is borrowed.
    const padded = frameFromNative(&buffer, 2, 2, 16, std.math.nan(f32)) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 32), padded.pixels.len);
    try testing.expectEqual(@as(f32, 1), padded.scale);
}
