//! Native macOS window example entry point.
//!
//! This file glues the macOS platform adapter (`src/platform/macos.zig`), the
//! CoreText font adapter (`src/platform/coretext.zig`), the retained `App`
//! integration (`src/app.zig`), headless controls and the host-driven
//! `runtime.Runtime` loop into a runnable application window.
//!
//! Ownership and lifetimes:
//! - `WindowApp`, the `macos.Window` value and the `macos.EventSink` are stack
//!   locals of `run()` that live until after `Window.destroy` returns. Their
//!   addresses never move, so the runtime host/hook contexts and the pointers
//!   stored by the platform shim remain valid for the entire native event loop.
//! - `WindowApp.coretext` owns the CoreText engine handle. `WindowApp.ui` and
//!   its controls borrow a `font.Engine` from it and are deinitialized before
//!   the CoreText engine is released.
//! - `WindowApp.window` points at the stack `Window` while it exists and is
//!   cleared before `destroy`. Callbacks arriving after teardown cannot reach a
//!   destroyed window through this module.
//! - `macos.Frame.pixels` is borrowed from the window and is only written to
//!   between `frame()` and the runtime's present callback. The slice is never
//!   retained.
//! - Native text and composition bytes are copied into fixed host event slots
//!   before entering the runtime queue; queued slices stay valid until the
//!   runtime delivers the batch.
//!
//! Host loop and reentrancy:
//! - Native callbacks run on the main thread. They convert the event into a
//!   `runtime.Event` (or apply a direct scroll route), request `.input`, latch
//!   the wakeup and drain the runtime until no immediate work remains.
//! - The runtime owns the delivery, layout, semantics and paint phases. A
//!   render/present failure is recorded once, stops the native window and ends
//!   the drain loop instead of spinning on failed work.
//! - `onEvent` rejects nested dispatch; if a platform call made inside a hook
//!   delivered an event synchronously, that nested event is dropped.

const std = @import("std");
const app_mod = @import("../app.zig");
const controls = @import("../controls.zig");
const core = @import("../core.zig");
const geometry = @import("../geometry.zig");
const input = @import("../input.zig");
const layout = @import("../layout.zig");
const paint = @import("../paint.zig");
const coretext = @import("../platform/coretext.zig");
const macos = @import("../platform/macos.zig");
const runtime = @import("../runtime.zig");

const default_width: u32 = 760;
const default_height: u32 = 700;
const window_title: [:0]const u8 = "Ziv - Native Controls";

const list_items = [_][]const u8{
    "01 · Native AppKit window",
    "02 · Retained App records and controls",
    "03 · CoreText system font",
    "04 · 保留式控件与系统字体",
    "05 · Host-driven runtime loop",
    "06 · Pointer hover, click and capture",
    "07 · Keyboard focus traversal",
    "08 · Text input caret and selection",
    "09 · Cmd+C / Cmd+X / Cmd+V clipboard",
    "10 · IME composition preview",
    "11 · Virtual list visible rows only",
    "12 · Mouse wheel scroll",
    "13 · Row selection and keyboard navigation",
    "14 · Semantic entries with roles",
    "15 · Software RGBA presentation",
    "16 · Full-frame rendering",
    "17 · Resize and backing scale tracking",
    "18 · Fixed-capacity layout slots",
    "19 · No steady-state redraws",
    "20 · Zero idle CPU",
    "21 · Fixed host event queue",
    "22 · Phase hooks: layout, semantics, paint",
    "23 · Runtime wakeup latch",
    "24 · macOS CoreText cascade fallback",
};

const max_queued_events = 8;
const max_event_text = 256;
const max_drain_turns = 64;
const named_key_base: u32 = 0x110000;

const Timespec = extern struct {
    tv_sec: i64,
    tv_nsec: i64,
};

extern "c" fn clock_gettime(clock_id: c_int, tp: *Timespec) c_int;
const clock_monotonic: c_int = 6;

const EventSlot = struct {
    event: runtime.Event = undefined,
    text: [max_event_text]u8 = undefined,
};

const WindowApp = struct {
    initialized: bool = false,
    coretext: coretext.Engine = .{},
    ui: app_mod.App = undefined,
    runtime: runtime.Runtime = undefined,
    window: ?*macos.Window = null,

    event_slots: [max_queued_events]EventSlot = undefined,
    event_head: usize = 0,
    event_tail: usize = 0,
    event_count: usize = 0,
    event_buffer: [max_queued_events]runtime.Event = undefined,
    wake_pending: bool = false,
    draining: bool = false,
    rendered_this_turn: bool = false,

    logical_width: f32 = @floatFromInt(default_width),
    logical_height: f32 = @floatFromInt(default_height),
    pixel_width: u32 = 0,
    pixel_height: u32 = 0,
    scale: f32 = 1,
    failed: bool = false,
    in_callback: bool = false,

    counter_node: core.NodeId = undefined,
    progress_node: core.NodeId = undefined,
    counter: u32 = 0,
    count_buffer: [64]u8 = undefined,

    fn init(self: *WindowApp) !void {
        self.* = .{
            .ui = undefined,
            .runtime = undefined,
        };
        self.coretext = try coretext.Engine.init();
        errdefer self.coretext.deinit();

        const root_style: layout.Style = .{
            .direction = .column,
            .padding = geometry.Edges.all(24),
            .gap = 12,
            .clip = true,
        };
        try self.ui.init(self.coretext.font(), root_style, paint.Color.rgb(10, 16, 28));
        errdefer self.ui.deinit();
        self.ui.setClipboard(.{
            .context = @ptrCast(self),
            .read = &clipboardRead,
            .write = &clipboardWrite,
        });

        self.runtime = try runtime.Runtime.init(hostInterface(self), hooks(self), self.event_buffer[0..]);
        errdefer self.runtime.deinit();

        try self.buildUi();
        self.initialized = true;
    }

    fn deinit(self: *WindowApp) void {
        if (!self.initialized) return;
        self.initialized = false;
        self.runtime.deinit();
        self.ui.deinit();
        self.coretext.deinit();
        self.event_count = 0;
        self.event_head = 0;
        self.event_tail = 0;
        self.window = null;
    }

    fn buildUi(self: *WindowApp) !void {
        const header_fill = paint.Color.rgb(19, 34, 58);
        const header_border = paint.Color.rgb(39, 64, 95);
        const card_fill = paint.Color.rgb(17, 27, 44);
        const card_border = paint.Color.rgb(35, 52, 78);
        const muted = paint.Color.rgb(148, 163, 184);
        const accent = paint.Color.rgb(147, 197, 253);

        const root = self.ui.rootId();
        const header = try self.ui.create(root, .{
            .widget = .{ .panel = .{
                .fill = header_fill,
                .border = header_border,
                .border_width = 1,
            } },
            .style = .{
                .direction = .column,
                .gap = 6,
                .padding = geometry.Edges.all(14),
                .width = .{ .percent = 100 },
            },
        });
        _ = try self.ui.create(header, .{
            .widget = .{ .label = controls.Label.init("Ziv · Retained Controls", .{
                .color = paint.Color.rgb(248, 250, 252),
                .font_size = 28,
            }) },
            .style = .{ .width = .{ .percent = 100 } },
        });
        _ = try self.ui.create(header, .{
            .widget = .{ .label = controls.Label.init(
                "CoreText system font · 保留式控件 · host-driven runtime",
                .{ .color = accent, .font_size = 14 },
            ) },
            .style = .{ .width = .{ .percent = 100 } },
        });

        const card = try self.ui.create(root, .{
            .widget = .{ .panel = .{
                .fill = card_fill,
                .border = card_border,
                .border_width = 1,
            } },
            .style = .{
                .direction = .column,
                .gap = 6,
                .padding = geometry.Edges.all(14),
                .width = .{ .percent = 100 },
            },
        });
        _ = try self.ui.create(card, .{
            .widget = .{ .label = controls.Label.init("COUNTER", .{
                .color = muted,
                .font_size = 11,
            }) },
            .style = .{ .width = .{ .percent = 100 } },
        });
        self.counter_node = try self.ui.create(card, .{
            .widget = .{ .label = controls.Label.init("Count: 0", .{
                .color = paint.Color.rgb(248, 250, 252),
                .font_size = 38,
            }) },
            .style = .{ .width = .{ .percent = 100 } },
        });

        const form = try self.ui.create(root, .{
            .widget = .{ .panel = .{
                .fill = card_fill,
                .border = card_border,
                .border_width = 1,
            } },
            .style = .{
                .direction = .column,
                .gap = 6,
                .padding = geometry.Edges.all(12),
                .width = .{ .percent = 100 },
            },
        });
        _ = try self.ui.create(form, .{
            .widget = .{ .label = controls.Label.init("TEXT INPUT · CMD+C / X / V · IME PREVIEW", .{
                .color = muted,
                .font_size = 11,
            }) },
            .style = .{ .width = .{ .percent = 100 } },
        });
        _ = try self.ui.create(form, .{
            .widget = .{ .text_input = controls.TextInput.init(
                "",
                "Type here, or paste with Cmd+V",
                .{
                    .height = 38,
                    .font_size = 15,
                    .fill = paint.Color.rgb(10, 18, 31),
                    .border = paint.Color.rgb(62, 95, 134),
                },
            ) },
            .style = .{ .width = .{ .percent = 100 } },
        });

        const list_panel = try self.ui.create(root, .{
            .widget = .{ .panel = .{
                .fill = card_fill,
                .border = card_border,
                .border_width = 1,
            } },
            .style = .{
                .direction = .column,
                .gap = 6,
                .padding = geometry.Edges.all(12),
                .width = .{ .percent = 100 },
            },
        });
        _ = try self.ui.create(list_panel, .{
            .widget = .{ .label = controls.Label.init("VIRTUAL LIST · 24 ROWS · WHEEL / ARROWS", .{
                .color = muted,
                .font_size = 11,
            }) },
            .style = .{ .width = .{ .percent = 100 } },
        });
        _ = try self.ui.create(list_panel, .{
            .widget = .{ .scroll_list = .{
                .items = list_items[0..],
                .style = .{
                    .fill = paint.Color.rgb(11, 19, 33),
                    .border = paint.Color.rgb(35, 52, 78),
                    .row_height = 26,
                    .font_size = 14,
                    .padding = geometry.Edges{ .top = 4, .right = 10, .bottom = 4, .left = 8 },
                },
                .selected = 0,
            } },
            .style = .{
                .width = .{ .percent = 100 },
                .height = .{ .fixed = 112 },
            },
        });

        const actions = try self.ui.create(root, .{
            .style = .{
                .direction = .row,
                .gap = 12,
                .width = .{ .percent = 100 },
            },
        });
        const primary_button: controls.ButtonStyle = .{
            .fill = paint.Color.rgb(30, 91, 184),
            .hover_fill = paint.Color.rgb(42, 111, 214),
            .active_fill = paint.Color.rgb(59, 130, 246),
            .border = paint.Color.rgb(92, 163, 255),
            .hover_border = paint.Color.rgb(147, 197, 253),
            .focus_border = paint.Color.rgb(251, 191, 36),
        };
        const secondary_button: controls.ButtonStyle = .{
            .fill = paint.Color.rgb(28, 47, 74),
            .hover_fill = paint.Color.rgb(38, 64, 95),
            .active_fill = paint.Color.rgb(51, 87, 127),
            .border = paint.Color.rgb(62, 95, 134),
            .hover_border = paint.Color.rgb(100, 140, 186),
            .focus_border = paint.Color.rgb(251, 191, 36),
        };
        _ = try self.ui.create(actions, .{
            .widget = .{ .button = controls.Button.init("Increment", primary_button) },
            .action = .{ .context = @ptrCast(self), .callback = &onIncrement },
        });
        _ = try self.ui.create(actions, .{
            .widget = .{ .button = controls.Button.init("Reset", secondary_button) },
            .action = .{ .context = @ptrCast(self), .callback = &onReset },
        });

        const toggle_row = try self.ui.create(root, .{
            .style = .{
                .direction = .row,
                .gap = 12,
                .width = .{ .percent = 100 },
                .wrap = .wrap,
                .justify = .space_between,
                .align_items = .center,
            },
        });
        _ = try self.ui.create(toggle_row, .{
            .widget = .{ .checkbox = controls.Checkbox.init("Remember choice", .{
                .font_size = 14,
                .checked_fill = paint.Color.rgb(30, 91, 184),
            }) },
        });
        _ = try self.ui.create(toggle_row, .{
            .widget = .{ .@"switch" = controls.Switch.init("Enable accent", .{
                .font_size = 14,
                .track_on = paint.Color.rgb(30, 91, 184),
            }) },
        });
        self.progress_node = try self.ui.create(toggle_row, .{
            .widget = .{ .progress_bar = controls.ProgressBar.init(0, .{
                .height = 10,
                .fill = paint.Color.rgb(59, 130, 246),
            }) },
            .style = .{ .width = .{ .fixed = 140 } },
        });

        _ = try self.ui.create(root, .{
            .widget = .{ .label = controls.Label.init(
                "Tab focus · Space/Enter activate · Esc clear focus · pointer click",
                .{ .color = muted, .font_size = 12 },
            ) },
            .style = .{ .width = .{ .percent = 100 } },
        });
    }

    fn setCounter(self: *WindowApp, value: u32) void {
        self.counter = value;
        const text = std.fmt.bufPrint(&self.count_buffer, "Count: {d}", .{value}) catch return;
        self.ui.setText(self.counter_node, text) catch {};
        const progress = @as(f32, @floatFromInt(@min(value, 10))) / 10;
        _ = self.ui.setProgress(self.progress_node, progress) catch false;
    }

    fn scheduleFromUi(self: *WindowApp, rt: *runtime.Runtime) void {
        if (self.ui.needsLayout()) rt.request(.layout);
        if (self.ui.needsSemantics()) rt.request(.semantics);
        if (self.ui.needsPaint()) rt.request(.paint);
    }

    fn applyMetrics(
        self: *WindowApp,
        logical_width: f32,
        logical_height: f32,
        pixel_width: u32,
        pixel_height: u32,
        raw_scale: f32,
    ) void {
        const next_width = sanitizeDimension(logical_width, self.logical_width);
        const next_height = sanitizeDimension(logical_height, self.logical_height);
        const next_scale = validScale(raw_scale) orelse self.scale;
        if (next_width == self.logical_width and
            next_height == self.logical_height and
            pixel_width == self.pixel_width and
            pixel_height == self.pixel_height and
            next_scale == self.scale)
        {
            return;
        }
        self.logical_width = next_width;
        self.logical_height = next_height;
        self.pixel_width = pixel_width;
        self.pixel_height = pixel_height;
        self.scale = next_scale;
        self.ui.resize(next_width, next_height, pixel_width, pixel_height, next_scale);
    }

    /// Adopt dimensions reported by an actual framebuffer, avoiding a redundant
    /// resize when the metrics already match what was reported by an event.
    fn syncFrameMetrics(self: *WindowApp) void {
        const window = self.window orelse return;
        const frame = window.frame() orelse return;
        if (frame.width == 0 or frame.height == 0) return;
        const scale = validScale(frame.scale) orelse self.scale;
        if (frame.width == self.pixel_width and
            frame.height == self.pixel_height and
            scale == self.scale)
        {
            return;
        }
        self.applyMetrics(self.logical_width, self.logical_height, frame.width, frame.height, scale);
    }

    fn enqueue(self: *WindowApp, event: runtime.Event) !void {
        if (self.event_count == max_queued_events) return error.EventQueueFull;
        const index = self.event_tail;
        const slot = &self.event_slots[index];
        slot.event = event;
        switch (slot.event) {
            .text => |*text_event| {
                if (text_event.bytes.len > max_event_text) return error.EventTextTooLong;
                @memcpy(slot.text[0..text_event.bytes.len], text_event.bytes);
                text_event.bytes = slot.text[0..text_event.bytes.len];
            },
            .composition => |*composition_event| {
                if (composition_event.bytes.len > max_event_text) return error.EventTextTooLong;
                @memcpy(slot.text[0..composition_event.bytes.len], composition_event.bytes);
                composition_event.bytes = slot.text[0..composition_event.bytes.len];
            },
            else => {},
        }
        self.event_tail = (index + 1) % max_queued_events;
        self.event_count += 1;
        self.runtime.request(.input);
    }

    fn drain(self: *WindowApp) void {
        if (self.failed or self.draining) return;
        self.draining = true;
        defer self.draining = false;

        var turns: usize = 0;
        while (!self.failed and turns < max_drain_turns) : (turns += 1) {
            if (!self.wake_pending and !self.runtime.hasImmediateWork() and self.event_count == 0) return;
            self.wake_pending = false;
            _ = self.runtime.update() catch |err| {
                self.fail("runtime", err);
                return;
            };
        }
        if (!self.failed) self.fail("runtime", error.UpdateLoopStalled);
    }

    fn handleEvent(self: *WindowApp, event: macos.Event) !void {
        switch (event) {
            .close => {
                if (self.window) |window| window.stop();
            },
            .resize => |resize| {
                self.applyMetrics(
                    resize.width,
                    resize.height,
                    resize.pixel_width,
                    resize.pixel_height,
                    resize.scale,
                );
                try self.enqueue(.{ .resize = .{
                    .width = extentToU32(self.logical_width),
                    .height = extentToU32(self.logical_height),
                } });
                self.drain();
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
                } else {
                    pixel_width = scaledPixels(self.logical_width, requested);
                    pixel_height = scaledPixels(self.logical_height, requested);
                }
                self.applyMetrics(self.logical_width, self.logical_height, pixel_width, pixel_height, scale);
                try self.enqueue(.{ .scale = .{ .scale = self.scale } });
                self.drain();
            },
            .input => |input_event| switch (input_event) {
                .pointer => |pointer_event| {
                    try self.enqueue(.{ .pointer = .{
                        .phase = mapPointerPhase(pointer_event.phase),
                        .x = pointer_event.position.x,
                        .y = pointer_event.position.y,
                    } });
                    self.drain();
                },
                .scroll => |scroll_event| {
                    if (self.ui.scroll(scroll_event)) {
                        self.runtime.request(.paint);
                        self.drain();
                    }
                },
                .key => |key_event| {
                    try self.enqueue(.{ .key = .{
                        .key = encodeKey(key_event.key),
                        .pressed = key_event.phase == .down,
                        .repeat = key_event.repeat,
                        .mods = .{
                            .shift = key_event.modifiers.shift,
                            .control = key_event.modifiers.control,
                            .alt = key_event.modifiers.alt,
                            .primary = key_event.modifiers.meta,
                        },
                    } });
                    self.drain();
                },
                .text => |text_event| {
                    try self.enqueue(.{ .text = .{ .bytes = text_event.text } });
                    self.drain();
                },
                .composition => |composition_event| {
                    try self.enqueue(.{ .composition = .{
                        .bytes = composition_event.text,
                        .cursor = composition_event.selection_end orelse 0,
                        .committed = composition_event.phase == .commit,
                    } });
                    self.drain();
                },
            },
        }
    }

    fn fail(self: *WindowApp, stage: []const u8, err: anyerror) void {
        if (self.failed) return;
        self.failed = true;
        std.debug.print("ziv-macos: {s} failed: {s}\n", .{ stage, @errorName(err) });
        if (self.window) |window| window.stop();
    }
};

fn asWindowApp(context: ?*anyopaque) ?*WindowApp {
    const raw = context orelse return null;
    return @ptrCast(@alignCast(raw));
}

fn hostInterface(self: *WindowApp) runtime.Host {
    return .{
        .context = @ptrCast(self),
        .poll_events = hostPollEvents,
        .now_ns = hostNowNs,
        .request_wakeup = hostRequestWakeup,
        .present = hostPresent,
    };
}

fn hooks(self: *WindowApp) runtime.Hooks {
    return .{
        .context = @ptrCast(self),
        .deliver_events = hookDeliverEvents,
        .layout = hookLayout,
        .semantics = hookSemantics,
        .paint = hookPaint,
    };
}

fn hostPollEvents(context: *anyopaque, out: []runtime.Event) runtime.PollResult {
    const self = asWindowApp(context) orelse return .{};
    var copied: usize = 0;
    while (copied < out.len and self.event_count > 0) : (copied += 1) {
        const slot = &self.event_slots[self.event_head];
        out[copied] = slot.event;
        self.event_head = (self.event_head + 1) % max_queued_events;
        self.event_count -= 1;
    }
    return .{ .count = copied, .more = self.event_count > 0, .step = .ok };
}

fn hostNowNs(context: *anyopaque) i64 {
    _ = context;
    var ts: Timespec = .{ .tv_sec = 0, .tv_nsec = 0 };
    if (clock_gettime(clock_monotonic, &ts) != 0) return 0;
    const seconds = std.math.mul(i64, ts.tv_sec, std.time.ns_per_s) catch return std.math.maxInt(i64);
    return std.math.add(i64, seconds, ts.tv_nsec) catch std.math.maxInt(i64);
}

fn hostRequestWakeup(context: *anyopaque, wake: runtime.Wake) void {
    const self = asWindowApp(context) orelse return;
    switch (wake) {
        .none => {},
        else => self.wake_pending = true,
    }
}

fn hostPresent(context: *anyopaque, frame: runtime.Frame) runtime.Step {
    _ = frame;
    const self = asWindowApp(context) orelse return .ok;
    if (!self.rendered_this_turn) return .ok;
    self.rendered_this_turn = false;
    if (self.window) |window| window.present();
    return .ok;
}

fn hookDeliverEvents(
    context: ?*anyopaque,
    rt: *runtime.Runtime,
    events: []const runtime.Event,
) runtime.Step {
    const self = asWindowApp(context) orelse return .failed;
    for (events) |event| {
        switch (event) {
            .pointer => |pointer_event| {
                _ = self.ui.pointer(.{
                    .phase = mapRuntimePointerPhase(pointer_event.phase),
                    .position = .{ .x = pointer_event.x, .y = pointer_event.y },
                    .button = if (pointer_event.phase == .move) null else .primary,
                });
            },
            .key => |key_event| {
                if (decodeKey(key_event.key)) |key| {
                    _ = self.ui.key(.{
                        .phase = if (key_event.pressed) .down else .up,
                        .key = key,
                        .modifiers = .{
                            .shift = key_event.mods.shift,
                            .control = key_event.mods.control,
                            .alt = key_event.mods.alt,
                            .meta = key_event.mods.primary,
                        },
                        .repeat = key_event.repeat,
                    });
                }
            },
            .text => |text_event| {
                _ = self.ui.text(.{ .text = text_event.bytes });
            },
            .composition => |composition_event| {
                _ = self.ui.composition(.{
                    .phase = if (composition_event.committed) .commit else .update,
                    .text = composition_event.bytes,
                });
            },
            .resize, .scale, .wake, .message => {},
        }
    }
    self.scheduleFromUi(rt);
    return .ok;
}

fn hookLayout(context: ?*anyopaque, rt: *runtime.Runtime, now_ns: i64) runtime.Step {
    _ = now_ns;
    const self = asWindowApp(context) orelse return .failed;
    self.syncFrameMetrics();
    if (self.failed) return .failed;
    self.ui.layout();
    self.scheduleFromUi(rt);
    return .ok;
}

fn hookSemantics(context: ?*anyopaque, rt: *runtime.Runtime, now_ns: i64) runtime.Step {
    _ = rt;
    _ = now_ns;
    const self = asWindowApp(context) orelse return .failed;
    self.ui.refreshSemantics();
    return .ok;
}

fn hookPaint(context: ?*anyopaque, rt: *runtime.Runtime, now_ns: i64) runtime.Step {
    _ = rt;
    _ = now_ns;
    const self = asWindowApp(context) orelse return .failed;
    self.rendered_this_turn = false;
    self.syncFrameMetrics();
    if (self.failed) return .failed;
    if (self.ui.needsLayout()) self.ui.layout();

    const window = self.window orelse return .ok;
    const frame = window.frame() orelse return .ok;
    if (frame.width == 0 or frame.height == 0) return .ok;

    const pixel_width: usize = @intCast(frame.width);
    const pixel_height: usize = @intCast(frame.height);
    const stride: usize = @intCast(frame.stride);
    const row_bytes = std.math.mul(usize, pixel_width, 4) catch {
        self.fail("render", error.InvalidFrame);
        return .failed;
    };
    if (stride < row_bytes) {
        self.fail("render", error.InvalidFrame);
        return .failed;
    }
    const required_bytes = std.math.mul(usize, stride, pixel_height) catch {
        self.fail("render", error.InvalidFrame);
        return .failed;
    };
    if (frame.pixels.len < required_bytes) {
        self.fail("render", error.InvalidFrame);
        return .failed;
    }

    self.ui.render(frame.pixels, pixel_width, pixel_height, stride) catch |err| {
        self.fail("render", err);
        return .failed;
    };
    self.rendered_this_turn = true;
    return .ok;
}

fn onEvent(context: ?*anyopaque, event: macos.Event) void {
    const app = asWindowApp(context) orelse return;
    if (app.failed or app.in_callback or app.window == null) return;

    app.in_callback = true;
    defer app.in_callback = false;

    app.handleEvent(event) catch |err| {
        app.fail("event", err);
    };
}

fn clipboardWrite(context: ?*anyopaque, text: []const u8) void {
    _ = context;
    macos.clipboardWrite(text);
}

fn clipboardRead(context: ?*anyopaque, buffer: []u8) ?[]const u8 {
    _ = context;
    return macos.clipboardRead(buffer);
}

fn onIncrement(context: ?*anyopaque, node: core.NodeId) void {
    _ = node;
    const app = asWindowApp(context) orelse return;
    app.setCounter(app.counter +| 1);
}

fn onReset(context: ?*anyopaque, node: core.NodeId) void {
    _ = node;
    const app = asWindowApp(context) orelse return;
    app.setCounter(0);
}

fn encodeKey(key: input.Key) u32 {
    return switch (key) {
        .named => |named| named_key_base + @as(u32, @backingInt(named)),
        .character => |codepoint| @as(u32, codepoint),
    };
}

fn decodeKey(code: u32) ?input.Key {
    if (code >= named_key_base) {
        const offset = code - named_key_base;
        const named = std.enums.fromInt(input.NamedKey, offset) orelse return null;
        return .{ .named = named };
    }
    if (code == 0 or code > 0x10FFFF) return null;
    if (code >= 0xD800 and code <= 0xDFFF) return null;
    return .{ .character = @intCast(code) };
}

fn mapPointerPhase(phase: input.PointerPhase) runtime.PointerPhase {
    return switch (phase) {
        .move => .move,
        .down => .down,
        .up => .up,
        .cancel => .cancel,
    };
}

fn mapRuntimePointerPhase(phase: runtime.PointerPhase) input.PointerPhase {
    return switch (phase) {
        .move => .move,
        .down => .down,
        .up => .up,
        .cancel => .cancel,
    };
}

fn validScale(value: f32) ?f32 {
    if (!std.math.isFinite(value) or value <= 0) return null;
    return value;
}

fn sanitizeDimension(value: f32, fallback: f32) f32 {
    if (!std.math.isFinite(value)) return fallback;
    if (value <= 0) return 0;
    return @min(value, 100_000);
}

fn extentToU32(value: f32) u32 {
    if (!std.math.isFinite(value) or value <= 0) return 0;
    const rounded = @round(value);
    if (!(rounded > 0)) return 0;
    const limit: f32 = @floatFromInt(std.math.maxInt(u32));
    if (rounded >= limit) return std.math.maxInt(u32);
    return @intFromFloat(rounded);
}

fn scaledPixels(points: f32, scale: f32) u32 {
    if (!std.math.isFinite(points) or points <= 0) return 0;
    return extentToU32(points * scale);
}

fn run() bool {
    var app: WindowApp = undefined;
    app.init() catch |err| {
        std.debug.print("ziv-macos: failed to initialize: {s}\n", .{@errorName(err)});
        return false;
    };
    defer app.deinit();

    // The shim stores this pointer, so `sink` must outlive `window.run()` and
    // `window.destroy()`. Both it and `app` are stack locals of `run`.
    var sink = macos.EventSink{ .context = &app, .callback = &onEvent };

    var window = macos.Window.create(window_title, default_width, default_height, &sink) catch {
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
    app.scheduleFromUi(&app.runtime);
    app.drain();
    if (app.failed) return false;

    window.run();
    return !app.failed;
}

pub fn main() void {
    if (!run()) std.process.exit(1);
}

const testing = std.testing;

test "key encoding round-trips named and character keys" {
    const keys = [_]input.Key{
        .{ .named = .tab },
        .{ .named = .escape },
        .{ .named = .enter },
        .{ .character = 'a' },
        .{ .character = 0x4E2D },
    };
    for (keys) |key| {
        const decoded = decodeKey(encodeKey(key)) orelse return error.UnexpectedNull;
        try testing.expectEqual(key, decoded);
    }
    try testing.expect(decodeKey(0) == null);
    try testing.expect(decodeKey(0xD800) == null);
    try testing.expect(decodeKey(0x11FFFF) == null);
}

test "pointer phases map both ways" {
    const phases = [_]input.PointerPhase{ .move, .down, .up, .cancel };
    for (phases) |phase| {
        try testing.expectEqual(phase, mapRuntimePointerPhase(mapPointerPhase(phase)));
    }
}

test "extent conversion clamps and sanitizes dimensions" {
    try testing.expectEqual(@as(u32, 0), extentToU32(-1));
    try testing.expectEqual(@as(u32, 0), extentToU32(std.math.nan(f32)));
    try testing.expectEqual(@as(u32, 720), extentToU32(720));
    try testing.expectEqual(std.math.maxInt(u32), extentToU32(1.0e30));
    try testing.expectEqual(@as(f32, 0), sanitizeDimension(-5, 10));
    try testing.expectEqual(@as(f32, 10), sanitizeDimension(std.math.inf(f32), 10));
}

test "example control tree fits the default viewport and exposes roles" {
    var app: WindowApp = undefined;
    try app.init();
    defer app.deinit();
    app.ui.resize(
        @floatFromInt(default_width),
        @floatFromInt(default_height),
        default_width,
        default_height,
        1,
    );
    app.ui.layout();
    app.ui.refreshSemantics();
    var saw_input = false;
    var saw_list = false;
    var saw_button = false;
    var saw_checkbox = false;
    var saw_switch = false;
    var saw_progress = false;
    for (app.ui.semantics()) |entry| {
        try testing.expect(entry.rect.x >= 0 and entry.rect.y >= 0);
        try testing.expect(entry.rect.x + entry.rect.width <= @as(f32, @floatFromInt(default_width)) + 0.01);
        try testing.expect(entry.rect.y + entry.rect.height <= @as(f32, @floatFromInt(default_height)) + 0.01);
        switch (entry.role) {
            .text_input => saw_input = true,
            .list => saw_list = true,
            .button => saw_button = true,
            .checkbox => saw_checkbox = true,
            .@"switch" => saw_switch = true,
            .progress_bar => saw_progress = true,
            else => {},
        }
    }
    try testing.expect(saw_input);
    try testing.expect(saw_list);
    try testing.expect(saw_button);
    try testing.expect(saw_checkbox);
    try testing.expect(saw_switch);
    try testing.expect(saw_progress);
}
