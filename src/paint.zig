//! Retained, backend-independent draw commands.
//!
//! Commands are compact values suitable for caller-owned frame storage. They
//! reference no native window, GPU object, allocator or backend resource, so a
//! list may be built without a host and consumed later by any renderer.
//!
//! A command list is interpreted in painter-algorithm order: each command acts
//! on the result of the commands before it. `push_clip` narrows the active clip
//! to the intersection of the previous clip and the supplied rectangle;
//! `pop_clip` restores the previous clip. An empty intersection stays empty
//! until popped. Clip tracking is provider-side (see `Clip`) and balanced
//! push/pop pairs are expected around drawing commands.

const std = @import("std");
const geometry = @import("geometry.zig");

pub const Point = geometry.Point;
pub const Size = geometry.Size;
pub const Rect = geometry.Rect;
pub const Edges = geometry.Edges;

/// Straight (non-premultiplied) RGBA color with 8 bits per channel.
///
/// A color is plain data and is copied by value. The software renderer uses
/// straight-alpha source-over compositing, so `a` is the opacity of the color
/// and `r`, `g`, `b` remain unassociated with it.
pub const Color = struct {
    r: u8 = 0,
    g: u8 = 0,
    b: u8 = 0,
    a: u8 = 255,

    pub const transparent: Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    pub const black: Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 };
    pub const white: Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };

    pub fn init(r: u8, g: u8, b: u8, a: u8) Color {
        return .{ .r = r, .g = g, .b = b, .a = a };
    }

    /// Builds an opaque color (`a == 255`).
    pub fn rgb(r: u8, g: u8, b: u8) Color {
        return .{ .r = r, .g = g, .b = b, .a = 255 };
    }

    pub fn withAlpha(self: Color, a: u8) Color {
        return .{ .r = self.r, .g = self.g, .b = self.b, .a = a };
    }

    pub fn eql(self: Color, other: Color) bool {
        return self.r == other.r and self.g == other.g and
            self.b == other.b and self.a == other.a;
    }
};

/// `rect` is half-open and in logical pixels. The software renderer covers a
/// pixel when its center lies inside the rectangle.
pub const FillRect = struct {
    rect: Rect,
    color: Color,
};

/// Draws a border of `width` logical pixels entirely inside `rect`.
///
/// A non-positive, non-finite or oversized width collapses to either no border
/// or a solid fill of `rect`. The four border bands do not overlap, so a
/// translucent border blends once at corners.
pub const StrokeRect = struct {
    rect: Rect,
    color: Color,
    width: f32 = 1,
};

/// A single retained draw command. Payloads are plain values; no command owns
/// memory or borrows external data.
pub const Command = union(enum) {
    /// Replaces every pixel of the target with `color` (alpha included).
    clear: Color,
    fill_rect: FillRect,
    stroke_rect: StrokeRect,
    /// Intersects the active clip with this rectangle.
    push_clip: Rect,
    /// Restores the clip saved by the matching `push_clip`.
    pop_clip,
};

/// True when `rect` has finite, strictly positive extents. Such a rectangle is
/// meaningful to clip and rasterize; degenerate, NaN and infinite rectangles
/// are ignored.
pub fn isDrawableRect(rect: Rect) bool {
    if (!std.math.isFinite(rect.x) or !std.math.isFinite(rect.y) or
        !std.math.isFinite(rect.width) or !std.math.isFinite(rect.height))
    {
        return false;
    }
    return rect.width > 0 and rect.height > 0;
}

/// Effective clip state used by consumers and producers.
///
/// `.unbounded` accepts every drawable rectangle. Intersecting with a
/// degenerate or non-finite rectangle yields `.empty`; once empty, further
/// intersections stay empty until a consumer pops back to an earlier clip.
pub const Clip = union(enum) {
    unbounded,
    rect: Rect,
    empty,

    /// Builds a clip from a rectangle, collapsing unusable rectangles to empty.
    pub fn fromRect(rect: Rect) Clip {
        return if (isDrawableRect(rect)) .{ .rect = rect } else .empty;
    }

    /// Returns the intersection of this clip with `rect`.
    pub fn intersect(self: Clip, rect: Rect) Clip {
        if (!isDrawableRect(rect)) return .empty;
        return switch (self) {
            .empty => .empty,
            .unbounded => .{ .rect = rect },
            .rect => |current| if (isDrawableRect(current))
                if (current.intersection(rect)) |overlap|
                    .{ .rect = overlap }
                else
                    .empty
            else
                .empty,
        };
    }
};

/// A contiguous list of retained commands.
///
/// `initFixed` borrows caller storage and reports `CommandListFull` when it is
/// exhausted. `initGrowable` stores a caller-supplied allocator and owns its
/// buffer; the allocator state must outlive the list. `deinit` frees only an
/// owned buffer and resets the list to an empty, non-owning state. Copying an
/// owning list does not duplicate its buffer.
///
/// `append` and `appendSlice` may relocate owned storage, invalidating every
/// slice previously returned by `slice`; fixed storage never relocates.
/// `reset` clears `len` without freeing or relocating storage. `slice` borrows
/// the list contents until the next mutation or `deinit`. On a failed append
/// the list keeps its previous contents and length.
pub const CommandList = struct {
    commands: []Command = &.{},
    len: usize = 0,
    allocator: ?std.mem.Allocator = null,

    pub const AppendError = error{ CommandListFull, OutOfMemory };

    /// Borrows `storage` for the lifetime of the list. No allocation occurs.
    pub fn initFixed(storage: []Command) CommandList {
        return .{ .commands = storage };
    }

    /// Stores `allocator`; allocation is deferred until capacity is needed.
    pub fn initGrowable(allocator: std.mem.Allocator) CommandList {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *CommandList) void {
        if (self.allocator) |allocator| {
            if (self.commands.len != 0) allocator.free(self.commands);
        }
        self.* = .{};
    }

    /// Drops all commands while keeping capacity and ownership.
    pub fn reset(self: *CommandList) void {
        self.len = 0;
    }

    /// Borrows the queued commands in painter order.
    pub fn slice(self: *const CommandList) []const Command {
        return self.commands[0..self.len];
    }

    pub fn append(self: *CommandList, command: Command) AppendError!void {
        try self.ensureCapacity(1);
        self.commands[self.len] = command;
        self.len += 1;
    }

    /// Copies `new_commands` after the current contents. `new_commands` must
    /// not alias this list because growth may relocate its storage.
    pub fn appendSlice(self: *CommandList, new_commands: []const Command) AppendError!void {
        if (new_commands.len == 0) return;
        try self.ensureCapacity(new_commands.len);
        @memcpy(self.commands[self.len..][0..new_commands.len], new_commands);
        self.len += new_commands.len;
    }

    pub fn clear(self: *CommandList, color: Color) AppendError!void {
        try self.append(.{ .clear = color });
    }

    pub fn fillRect(self: *CommandList, rect: Rect, color: Color) AppendError!void {
        try self.append(.{ .fill_rect = .{ .rect = rect, .color = color } });
    }

    pub fn strokeRect(
        self: *CommandList,
        rect: Rect,
        color: Color,
        width: f32,
    ) AppendError!void {
        try self.append(.{ .stroke_rect = .{ .rect = rect, .color = color, .width = width } });
    }

    pub fn pushClip(self: *CommandList, rect: Rect) AppendError!void {
        try self.append(.{ .push_clip = rect });
    }

    pub fn popClip(self: *CommandList) AppendError!void {
        try self.append(.pop_clip);
    }

    fn ensureCapacity(self: *CommandList, additional: usize) AppendError!void {
        const needed = std.math.add(usize, self.len, additional) catch {
            return if (self.allocator == null) error.CommandListFull else error.OutOfMemory;
        };
        if (needed <= self.commands.len) return;

        const allocator = self.allocator orelse return error.CommandListFull;
        var new_capacity: usize = if (self.commands.len == 0) 8 else self.commands.len;
        while (new_capacity < needed) {
            new_capacity = std.math.mul(usize, new_capacity, 2) catch needed;
        }
        const new_storage = if (self.commands.len == 0)
            try allocator.alloc(Command, new_capacity)
        else
            try allocator.realloc(self.commands, new_capacity);
        self.commands = new_storage;
    }
};

test "fixed command list preserves painter order and reports exhaustion" {
    const testing = @import("std").testing;
    var storage: [3]Command = undefined;
    var list = CommandList.initFixed(storage[0..]);
    defer list.deinit();

    try list.fillRect(.{ .x = 1, .y = 2, .width = 3, .height = 4 }, Color.rgb(10, 20, 30));
    try list.pushClip(.{ .x = 0, .y = 0, .width = 8, .height = 8 });
    try list.strokeRect(.{ .x = 1, .y = 1, .width = 5, .height = 5 }, Color.white, 2);

    try testing.expectError(error.CommandListFull, list.popClip());
    try testing.expectError(error.CommandListFull, list.fillRect(.{}, Color.black));

    const queued = list.slice();
    try testing.expectEqual(@as(usize, 3), queued.len);
    try testing.expectEqual(std.meta.activeTag(queued[0]), .fill_rect);
    try testing.expect(queued[0].fill_rect.rect.eql(.{ .x = 1, .y = 2, .width = 3, .height = 4 }));
    try testing.expect(queued[0].fill_rect.color.eql(Color.rgb(10, 20, 30)));
    try testing.expectEqual(std.meta.activeTag(queued[1]), .push_clip);
    try testing.expectEqual(std.meta.activeTag(queued[2]), .stroke_rect);
    try testing.expectEqual(@as(f32, 2), queued[2].stroke_rect.width);

    list.reset();
    try testing.expectEqual(@as(usize, 0), list.slice().len);
    try list.clear(Color.transparent);
    try testing.expectEqual(@as(usize, 1), list.slice().len);
    try testing.expectEqual(std.meta.activeTag(list.slice()[0]), .clear);
}

test "growable command list grows, resets and frees owned storage" {
    const testing = @import("std").testing;
    var list = CommandList.initGrowable(testing.allocator);
    defer list.deinit();
    try testing.expectEqual(@as(usize, 0), list.commands.len);

    for (0..40) |index| {
        try list.fillRect(
            .{ .x = @floatFromInt(index), .y = 0, .width = 1, .height = 1 },
            Color.rgb(@intCast(index), 0, 0),
        );
    }
    try testing.expectEqual(@as(usize, 40), list.slice().len);
    try testing.expect(list.commands.len >= 40);

    list.reset();
    try testing.expectEqual(@as(usize, 0), list.slice().len);
    try testing.expect(list.commands.len >= 40);
    try list.popClip();
    try testing.expectEqual(@as(usize, 1), list.slice().len);

    var fixed_storage: [1]Command = undefined;
    var fixed = CommandList.initFixed(fixed_storage[0..]);
    defer fixed.deinit();
    try fixed.appendSlice(list.slice());
    try testing.expectError(error.CommandListFull, fixed.appendSlice(list.slice()));
    try testing.expectEqual(std.meta.activeTag(fixed.slice()[0]), .pop_clip);
}

fn exerciseCommandList(allocator: std.mem.Allocator) !void {
    const testing = @import("std").testing;
    var list = CommandList.initGrowable(allocator);
    defer list.deinit();
    const batch = [_]Command{
        .{ .clear = Color.black },
        .{ .fill_rect = .{ .rect = .{ .x = 0, .y = 0, .width = 2, .height = 2 }, .color = Color.white } },
        .{ .push_clip = .{ .x = 0, .y = 0, .width = 1, .height = 1 } },
        .pop_clip,
    };
    for (0..9) |_| try list.appendSlice(batch[0..]);
    try testing.expectEqual(@as(usize, 36), list.slice().len);
}

test "growable command list unwinds allocation failure without partial appends" {
    try @import("std").testing.checkAllAllocationFailures(
        @import("std").testing.allocator,
        exerciseCommandList,
        .{},
    );
}

test "clip intersection collapses to empty and stays deterministic" {
    const testing = @import("std").testing;
    const outer: Rect = .{ .x = 0, .y = 0, .width = 10, .height = 10 };
    const inner: Rect = .{ .x = 5, .y = 5, .width = 10, .height = 10 };

    const activeTag = std.meta.activeTag;
    const unbounded: Clip = .unbounded;

    const unbounded_rect = unbounded.intersect(outer);
    try testing.expectEqual(activeTag(unbounded_rect), .rect);
    try testing.expect(unbounded_rect.rect.eql(outer));

    const overlap = unbounded_rect.intersect(inner);
    try testing.expectEqual(activeTag(overlap), .rect);
    try testing.expect(overlap.rect.eql(.{ .x = 5, .y = 5, .width = 5, .height = 5 }));

    const disjoint = overlap.intersect(.{ .x = 20, .y = 20, .width = 1, .height = 1 });
    try testing.expectEqual(activeTag(disjoint), .empty);
    try testing.expectEqual(activeTag(disjoint.intersect(outer)), .empty);

    try testing.expectEqual(activeTag(unbounded.intersect(.{ .x = 0, .y = 0, .width = 0, .height = 5 })), .empty);
    try testing.expectEqual(activeTag(unbounded.intersect(.{ .x = 0, .y = 0, .width = -1, .height = 5 })), .empty);
    try testing.expectEqual(activeTag(unbounded.intersect(.{ .x = 0, .y = 0, .width = std.math.inf(f32), .height = 5 })), .empty);
    try testing.expectEqual(activeTag(unbounded.intersect(.{ .x = std.math.nan(f32), .y = 0, .width = 5, .height = 5 })), .empty);
    try testing.expectEqual(activeTag(Clip.fromRect(.{ .x = 0, .y = 0, .width = 2, .height = 2 })), .rect);
    try testing.expectEqual(activeTag(Clip.fromRect(.{ .x = 0, .y = 0, .width = 2, .height = 0 })), .empty);
}
