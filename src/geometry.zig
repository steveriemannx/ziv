pub const Point = struct {
    x: f32 = 0,
    y: f32 = 0,

    pub fn eql(self: Point, other: Point) bool {
        return self.x == other.x and self.y == other.y;
    }
};

pub const Size = struct {
    width: f32 = 0,
    height: f32 = 0,

    pub fn eql(self: Size, other: Size) bool {
        return self.width == other.width and self.height == other.height;
    }
};

pub const Edges = struct {
    top: f32 = 0,
    right: f32 = 0,
    bottom: f32 = 0,
    left: f32 = 0,

    pub fn all(value: f32) Edges {
        return .{ .top = value, .right = value, .bottom = value, .left = value };
    }

    pub fn horizontal(self: Edges) f32 {
        return self.left + self.right;
    }

    pub fn vertical(self: Edges) f32 {
        return self.top + self.bottom;
    }
};

/// A half-open rectangle. A point on the right or bottom edge is outside.
pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    width: f32 = 0,
    height: f32 = 0,

    pub fn fromSize(initial_size: Size) Rect {
        return .{ .width = initial_size.width, .height = initial_size.height };
    }

    pub fn right(self: Rect) f32 {
        return self.x + self.width;
    }

    pub fn bottom(self: Rect) f32 {
        return self.y + self.height;
    }

    pub fn size(self: Rect) Size {
        return .{ .width = self.width, .height = self.height };
    }

    pub fn isEmpty(self: Rect) bool {
        return self.width <= 0 or self.height <= 0;
    }

    pub fn contains(self: Rect, point: Point) bool {
        return point.x >= self.x and point.y >= self.y and
            point.x < self.right() and point.y < self.bottom();
    }

    pub fn translate(self: Rect, offset: Point) Rect {
        return .{
            .x = self.x + offset.x,
            .y = self.y + offset.y,
            .width = self.width,
            .height = self.height,
        };
    }

    pub fn inset(self: Rect, edges: Edges) Rect {
        const width = @max(0, self.width - edges.horizontal());
        const height = @max(0, self.height - edges.vertical());
        return .{
            .x = self.x + edges.left,
            .y = self.y + edges.top,
            .width = width,
            .height = height,
        };
    }

    pub fn intersection(self: Rect, other: Rect) ?Rect {
        const x = @max(self.x, other.x);
        const y = @max(self.y, other.y);
        const end_x = @min(self.right(), other.right());
        const end_y = @min(self.bottom(), other.bottom());
        if (x >= end_x or y >= end_y) return null;
        return .{ .x = x, .y = y, .width = end_x - x, .height = end_y - y };
    }

    pub fn eql(self: Rect, other: Rect) bool {
        return self.x == other.x and self.y == other.y and
            self.width == other.width and self.height == other.height;
    }
};

test "rect containment and intersection use half-open edges" {
    const testing = @import("std").testing;
    const outer: Rect = .{ .x = 10, .y = 20, .width = 100, .height = 50 };
    try testing.expect(outer.contains(.{ .x = 10, .y = 20 }));
    try testing.expect(outer.contains(.{ .x = 109.5, .y = 69.5 }));
    try testing.expect(!outer.contains(.{ .x = 110, .y = 40 }));
    try testing.expect(!outer.contains(.{ .x = 20, .y = 70 }));

    const overlap = outer.intersection(.{ .x = 60, .y = 0, .width = 100, .height = 100 }).?;
    try testing.expect(overlap.eql(.{ .x = 60, .y = 20, .width = 50, .height = 50 }));
    try testing.expect(outer.intersection(.{ .x = 200, .y = 200, .width = 1, .height = 1 }) == null);
}

test "rect inset clamps collapsed dimensions and translate keeps size" {
    const testing = @import("std").testing;
    const rect: Rect = .{ .x = 5, .y = 6, .width = 10, .height = 8 };
    try testing.expect(rect.inset(Edges.all(2)).eql(.{ .x = 7, .y = 8, .width = 6, .height = 4 }));
    const collapsed = rect.inset(Edges.all(20));
    try testing.expect(collapsed.width == 0 and collapsed.height == 0 and collapsed.isEmpty());
    try testing.expect(rect.translate(.{ .x = -5, .y = 6 }).eql(.{ .x = 0, .y = 12, .width = 10, .height = 8 }));
}
