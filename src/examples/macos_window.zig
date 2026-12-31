//! Native macOS window example entry point.
//!
//! This file glues the macOS platform adapter (`src/platform/macos.zig`), the
//! headless showcase (`src/showcase.zig`) and an AppKit window into a small
//! runnable application. It is the only place that knows about both the
//! platform event loop and the showcase.
//!
//! Ownership and lifetimes:
//! - `App`, the `macos.Window` value and the `macos.EventSink` are stack locals
//!   of `run()` that live until after `Window.destroy` returns. Their
//!   addresses never move, so pointers stored by the platform shim remain
//!   valid for the entire native event loop.
//! - `App.window` points at the stack `Window` while it exists and is cleared
//!   before `destroy`. Callbacks arriving after teardown cannot reach a
//!   destroyed window through this module.
//! - `macos.Frame.pixels` is borrowed from the window and is only written to
//!   between `frame()` and `present()`. The slice is never retained.
//! - The title from `Showcase.title()` is passed through as a borrowed slice
//!   that remains valid for the entire lifetime of the window.
//!
//! Reentrancy:
//! - The platform callback runs on the main thread. `onEvent` rejects nested
//!   dispatch; if a platform call made inside `redraw` delivered an event
//!   synchronously, that nested event is dropped instead of recursively
//!   rendering. The adapter's event loop is expected to be non-reentrant.
//! - Errors that occur in a callback cannot be returned to the event loop:
//!   `App.fail` records the first error, prints it once to stderr, and stops
//!   the window. `run()` then returns `false` and `main` exits with status 1.

const std = @import("std");
const macos = @import("../platform/macos.zig");
const showcase = @import("../showcase.zig");

const default_width: u32 = 720;
const default_height: u32 = 480;

const App = struct {
    showcase: showcase.Showcase,
    window: ?*macos.Window = null,
    logical_width: f32 = @floatFromInt(default_width),
    logical_height: f32 = @floatFromInt(default_height),
    pixel_width: u32 = 0,
    pixel_height: u32 = 0,
    scale: f32 = 1,
    failed: bool = false,
    in_callback: bool = false,

    /// Fetch the window's current framebuffer, synchronize layout metrics with
    /// it (resizing the showcase only when something changed), render, and
    /// present. A missing or zero-sized framebuffer is treated as a transient
    /// state (for example while a window is minimized) and skipped without
    /// error; the next resize, scale or input event draws again.
    fn redraw(self: *App) !void {
        const window = self.window orelse return error.WindowUnavailable;
        const frame = window.frame() orelse return;
        if (frame.width == 0 or frame.height == 0) return;

        const pixel_width: usize = @intCast(frame.width);
        const pixel_height: usize = @intCast(frame.height);
        const stride: usize = @intCast(frame.stride);
        const row_bytes = std.math.mul(usize, pixel_width, 4) catch return error.InvalidFrame;
        if (stride < row_bytes) return error.InvalidFrame;
        const required_bytes = std.math.mul(usize, stride, pixel_height) catch return error.InvalidFrame;
        if (frame.pixels.len < required_bytes) return error.InvalidFrame;

        self.syncFrameMetrics(frame.width, frame.height, frame.scale);
        try self.showcase.render(frame.pixels, pixel_width, pixel_height, stride);
        window.present();
    }

    /// Adopt dimensions reported by an actual framebuffer, avoiding a redundant
    /// showcase resize when the metrics already match what was reported by an
    /// event.
    fn syncFrameMetrics(self: *App, width: u32, height: u32, raw_scale: f32) void {
        const scale = validScale(raw_scale) orelse self.scale;
        if (width == self.pixel_width and height == self.pixel_height and scale == self.scale) return;
        self.applyMetrics(width, height, scale);
    }

    fn applyMetrics(self: *App, width: u32, height: u32, raw_scale: f32) void {
        self.pixel_width = width;
        self.pixel_height = height;
        self.scale = validScale(raw_scale) orelse self.scale;
        self.showcase.resize(self.logical_width, self.logical_height, width, height, self.scale);
    }

    fn handleEvent(self: *App, event: macos.Event) !void {
        switch (event) {
            .close => {
                if (self.window) |window| window.stop();
            },
            .resize => |resize| {
                self.logical_width = resize.width;
                self.logical_height = resize.height;
                self.applyMetrics(resize.pixel_width, resize.pixel_height, resize.scale);
                try self.redraw();
            },
            .scale => |raw_scale| {
                const requested = validScale(raw_scale) orelse self.scale;
                var pixel_width = self.pixel_width;
                var pixel_height = self.pixel_height;
                var scale = requested;
                if (self.window) |window| {
                    if (window.frame()) |frame| {
                        if (frame.width > 0 and frame.height > 0) {
                            pixel_width = frame.width;
                            pixel_height = frame.height;
                            scale = validScale(frame.scale) orelse requested;
                        } else {
                            pixel_width = scaledPixels(self.logical_width, requested);
                            pixel_height = scaledPixels(self.logical_height, requested);
                        }
                    } else {
                        pixel_width = scaledPixels(self.logical_width, requested);
                        pixel_height = scaledPixels(self.logical_height, requested);
                    }
                }
                self.applyMetrics(pixel_width, pixel_height, scale);
                try self.redraw();
            },
            .input => |input_event| switch (input_event) {
                .pointer => |pointer_event| {
                    self.showcase.pointer(pointer_event);
                    try self.redraw();
                },
                .scroll => |scroll_event| {
                    self.showcase.scroll(scroll_event);
                    try self.redraw();
                },
                .key => |key_event| {
                    self.showcase.key(key_event);
                    // Releases are forwarded so the showcase can clear pressed
                    // state, but only presses request a new frame.
                    if (key_event.phase == .down) try self.redraw();
                },
                .text => |text_event| {
                    self.showcase.text(text_event);
                    try self.redraw();
                },
                .composition => |composition_event| {
                    self.showcase.composition(composition_event);
                    try self.redraw();
                },
            },
        }
    }

    fn fail(self: *App, stage: []const u8, err: anyerror) void {
        if (self.failed) return;
        self.failed = true;
        std.debug.print("ziv-macos: {s} failed: {s}\n", .{ stage, @errorName(err) });
    }
};

fn onEvent(context: ?*anyopaque, event: macos.Event) void {
    const raw = context orelse return;
    const app: *App = @ptrCast(@alignCast(raw));
    if (app.failed or app.in_callback or app.window == null) return;

    app.in_callback = true;
    defer app.in_callback = false;

    app.handleEvent(event) catch |err| {
        app.fail("redraw", err);
        if (app.window) |window| window.stop();
    };
}

fn validScale(value: f32) ?f32 {
    if (!std.math.isFinite(value) or value <= 0) return null;
    return value;
}

fn scaledPixels(points: f32, scale: f32) u32 {
    if (!std.math.isFinite(points) or points <= 0) return 0;
    const value = @round(points * scale);
    if (!(value > 0)) return 0;
    const limit: f32 = @floatFromInt(std.math.maxInt(u32));
    if (value >= limit) return std.math.maxInt(u32);
    return @intFromFloat(value);
}

fn run() bool {
    var app = App{ .showcase = showcase.Showcase.init() };
    defer app.showcase.deinit();

    // The shim stores this pointer, so `sink` must outlive `window.run()` and
    // `window.destroy()`. Both it and `app` are stack locals of `run`.
    var sink = macos.EventSink{ .context = &app, .callback = &onEvent };

    var window = macos.Window.create(showcase.Showcase.title(), default_width, default_height, &sink) catch {
        std.debug.print("ziv-macos: failed to create window: {s}\n", .{macos.Window.lastError()});
        return false;
    };
    defer {
        // Clear the back-pointer before destroying the window; keep `app`
        // alive until after destroy returns.
        app.window = null;
        window.destroy();
    }
    app.window = &window;

    // Draw before entering the native run loop so the window shows content
    // immediately when it is ordered front.
    app.redraw() catch |err| {
        app.fail("initial redraw", err);
        return false;
    };

    window.run();
    return !app.failed;
}

pub fn main() void {
    if (!run()) std.process.exit(1);
}
