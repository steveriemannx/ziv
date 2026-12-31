const std = @import("std");

pub const Node = struct {
    visible: bool = true,
    /// A new node needs an initial paint, layout pass and semantic update.
    /// `setVisible` currently requests paint only; hidden-node layout,
    /// input and semantics policies are not defined yet.
    paint_pending: bool = true,
    layout_pending: bool = true,
    semantics_pending: bool = true,

    pub fn setVisible(self: *Node, visible: bool) void {
        if (self.visible == visible) return;
        self.visible = visible;
        self.paint_pending = true;
    }

    pub fn requestPaint(self: *Node) void {
        self.paint_pending = true;
    }

    pub fn takePaintRequest(self: *Node) bool {
        const pending = self.paint_pending;
        self.paint_pending = false;
        return pending;
    }

    pub fn requestLayout(self: *Node) void {
        self.layout_pending = true;
    }

    pub fn takeLayoutRequest(self: *Node) bool {
        const pending = self.layout_pending;
        self.layout_pending = false;
        return pending;
    }

    pub fn requestSemantics(self: *Node) void {
        self.semantics_pending = true;
    }

    pub fn takeSemanticsRequest(self: *Node) bool {
        const pending = self.semantics_pending;
        self.semantics_pending = false;
        return pending;
    }
};

pub const NodeId = struct {
    scene: *const Scene,
    index: u32,
    generation: u32,

    pub fn eql(self: NodeId, other: NodeId) bool {
        return self.scene == other.scene and
            self.index == other.index and
            self.generation == other.generation;
    }
};

pub const Scene = struct {
    const max_slots: usize = std.math.maxInt(u32);

    pub const SlotState = enum(u8) { free, live, retired };

    /// Caller-visible only so fixed storage can be declared. Initialize slots
    /// through `initFixed`; their fields are managed by `Scene`.
    pub const Slot = struct {
        state: SlotState = .free,
        generation: u32 = 1,
        node: Node = .{},
        parent: ?NodeId = null,
        first_child: ?NodeId = null,
        last_child: ?NodeId = null,
        prev_sibling: ?NodeId = null,
        next_sibling: ?NodeId = null,
    };

    pub fn FixedStorage(comptime capacity: usize) type {
        return struct {
            slots: [capacity]Slot = defaultSlots(capacity),
        };
    }

    fn defaultSlots(comptime capacity: usize) [capacity]Slot {
        var slots: [capacity]Slot = undefined;
        for (&slots) |*slot| slot.* = .{};
        return slots;
    }

    pub const Error = error{
        OutOfMemory,
        SceneFull,
        StaleNode,
        ForeignNode,
        Cycle,
        TooManySlots,
    };

    slots: []Slot = &.{},
    allocator: ?std.mem.Allocator = null,

    /// The scene must stay at this address until all its NodeIds are discarded.
    pub fn initFixed(self: *Scene, storage: []Slot) error{TooManySlots}!void {
        if (storage.len > max_slots) return error.TooManySlots;
        self.* = .{ .slots = storage };
        for (self.slots) |*slot| slot.* = .{};
    }

    /// No allocation occurs until `create` needs capacity.
    pub fn initGrowable(self: *Scene, allocator: std.mem.Allocator) void {
        self.* = .{ .allocator = allocator };
    }

    pub fn deinit(self: *Scene) void {
        if (self.allocator) |allocator| {
            if (self.slots.len != 0) allocator.free(self.slots);
        }
        self.* = .{};
    }

    /// Creates a visible node with pending paint, layout and semantics requests.
    /// Growing storage may relocate slots, but existing NodeIds remain valid.
    pub fn create(self: *Scene) error{ OutOfMemory, SceneFull }!NodeId {
        for (self.slots, 0..) |*slot, index| {
            if (slot.state == .free) return self.makeLive(index);
        }
        return self.makeLive(try self.grow());
    }

    pub fn setVisible(self: *Scene, id: NodeId, visible: bool) error{ ForeignNode, StaleNode }!void {
        const slot = try self.getMut(id);
        slot.node.setVisible(visible);
    }

    pub fn isVisible(self: *const Scene, id: NodeId) error{ ForeignNode, StaleNode }!bool {
        return (try self.get(id)).node.visible;
    }

    pub fn takePaintRequest(self: *Scene, id: NodeId) error{ ForeignNode, StaleNode }!bool {
        return (try self.getMut(id)).node.takePaintRequest();
    }

    pub fn requestPaint(self: *Scene, id: NodeId) error{ ForeignNode, StaleNode }!void {
        (try self.getMut(id)).node.requestPaint();
    }

    pub fn requestLayout(self: *Scene, id: NodeId) error{ ForeignNode, StaleNode }!void {
        (try self.getMut(id)).node.requestLayout();
    }

    pub fn takeLayoutRequest(self: *Scene, id: NodeId) error{ ForeignNode, StaleNode }!bool {
        return (try self.getMut(id)).node.takeLayoutRequest();
    }

    pub fn requestSemantics(self: *Scene, id: NodeId) error{ ForeignNode, StaleNode }!void {
        (try self.getMut(id)).node.requestSemantics();
    }

    pub fn takeSemanticsRequest(self: *Scene, id: NodeId) error{ ForeignNode, StaleNode }!bool {
        return (try self.getMut(id)).node.takeSemanticsRequest();
    }

    pub fn parent(self: *const Scene, id: NodeId) error{ ForeignNode, StaleNode }!?NodeId {
        return (try self.get(id)).parent;
    }

    pub fn firstChild(self: *const Scene, id: NodeId) error{ ForeignNode, StaleNode }!?NodeId {
        return (try self.get(id)).first_child;
    }

    pub fn nextSibling(self: *const Scene, id: NodeId) error{ ForeignNode, StaleNode }!?NodeId {
        return (try self.get(id)).next_sibling;
    }

    /// Appends `child` to `parent`'s children, moving it from its old parent if
    /// necessary. Validates before changing links; failures leave both trees
    /// intact. Appending an existing direct child is a no-op.
    pub fn appendChild(
        self: *Scene,
        parent_id: NodeId,
        child_id: NodeId,
    ) error{ ForeignNode, StaleNode, Cycle }!void {
        const parent_index = try self.resolveIndex(parent_id);
        const child_index = try self.resolveIndex(child_id);
        if (self.isAncestor(child_id, parent_id)) return error.Cycle;

        const child_slot = &self.slots[child_index];
        if (child_slot.parent) |old_parent| {
            if (old_parent.eql(parent_id)) return;
        }

        if (self.detachFromParent(child_index)) |old_parent| {
            self.invalidateAncestors(old_parent);
        }

        const parent_slot = &self.slots[parent_index];
        const moved = &self.slots[child_index];
        if (parent_slot.last_child) |last_id| {
            const last_slot = &self.slots[last_id.index];
            last_slot.next_sibling = child_id;
            moved.prev_sibling = last_id;
        } else {
            parent_slot.first_child = child_id;
            moved.prev_sibling = null;
        }
        parent_slot.last_child = child_id;
        moved.parent = parent_id;
        moved.next_sibling = null;
        self.invalidateAncestors(parent_id);
    }

    /// Removes a node and its subtree from its parent without destroying it.
    pub fn detach(self: *Scene, id: NodeId) error{ ForeignNode, StaleNode }!void {
        const index = try self.resolveIndex(id);
        if (self.detachFromParent(index)) |old_parent| {
            self.invalidateAncestors(old_parent);
        }
    }

    /// Detaches and destroys the whole subtree. Every ID in it becomes stale
    /// before its slot can be reused. The former ancestors request a repaint.
    pub fn destroy(self: *Scene, id: NodeId) error{ ForeignNode, StaleNode }!void {
        const root_index = try self.resolveIndex(id);
        if (self.detachFromParent(root_index)) |old_parent| {
            self.invalidateAncestors(old_parent);
        }

        var current_index = root_index;
        while (true) {
            const current = &self.slots[current_index];
            if (current.first_child) |child_id| {
                current_index = child_id.index;
                continue;
            }
            const parent_id = current.parent;
            if (parent_id != null) _ = self.detachFromParent(current_index);
            self.releaseSlot(current_index);
            if (parent_id) |parent_value| {
                current_index = parent_value.index;
            } else {
                break;
            }
        }
    }

    fn makeLive(self: *Scene, index: usize) NodeId {
        const slot = &self.slots[index];
        std.debug.assert(slot.state == .free);
        const generation = slot.generation;
        slot.* = .{ .state = .live, .generation = generation };
        return .{ .scene = self, .index = @intCast(index), .generation = generation };
    }

    fn grow(self: *Scene) error{ OutOfMemory, SceneFull }!usize {
        const allocator = self.allocator orelse return error.SceneFull;
        const old_len = self.slots.len;
        if (old_len >= max_slots) return error.SceneFull;
        const new_len = if (old_len == 0)
            @min(@as(usize, 4), max_slots)
        else if (old_len > max_slots / 2)
            max_slots
        else
            @max(@as(usize, 4), old_len * 2);

        const new_slots = if (old_len == 0)
            try allocator.alloc(Slot, new_len)
        else
            try allocator.realloc(self.slots, new_len);
        self.slots = new_slots;
        for (self.slots[old_len..]) |*slot| slot.* = .{};
        return old_len;
    }

    fn releaseSlot(self: *Scene, index: usize) void {
        const slot = &self.slots[index];
        const generation = slot.generation;
        const exhausted = generation == std.math.maxInt(u32);
        slot.* = .{
            .state = if (exhausted) .retired else .free,
            .generation = if (exhausted) generation else generation + 1,
        };
    }

    fn resolveIndex(self: *const Scene, id: NodeId) error{ ForeignNode, StaleNode }!usize {
        if (id.scene != self) return error.ForeignNode;
        const index: usize = id.index;
        if (index >= self.slots.len) return error.StaleNode;
        const slot = &self.slots[index];
        if (slot.state != .live or slot.generation != id.generation) return error.StaleNode;
        return index;
    }

    fn get(self: *const Scene, id: NodeId) error{ ForeignNode, StaleNode }!*const Slot {
        return &self.slots[try self.resolveIndex(id)];
    }

    fn getMut(self: *Scene, id: NodeId) error{ ForeignNode, StaleNode }!*Slot {
        return &self.slots[try self.resolveIndex(id)];
    }

    fn isAncestor(self: *const Scene, ancestor: NodeId, node: NodeId) bool {
        var current: ?NodeId = node;
        while (current) |id| {
            if (id.eql(ancestor)) return true;
            current = self.slots[id.index].parent;
        }
        return false;
    }

    fn detachFromParent(self: *Scene, child_index: usize) ?NodeId {
        const child = &self.slots[child_index];
        const parent_id = child.parent orelse return null;
        const parent_slot = &self.slots[parent_id.index];
        std.debug.assert(parent_slot.state == .live);

        if (child.prev_sibling) |prev_id| {
            self.slots[prev_id.index].next_sibling = child.next_sibling;
        } else {
            parent_slot.first_child = child.next_sibling;
        }
        if (child.next_sibling) |next_id| {
            self.slots[next_id.index].prev_sibling = child.prev_sibling;
        } else {
            parent_slot.last_child = child.prev_sibling;
        }
        child.parent = null;
        child.prev_sibling = null;
        child.next_sibling = null;
        return parent_id;
    }

    fn invalidateAncestors(self: *Scene, start: ?NodeId) void {
        var current = start;
        while (current) |id| {
            const node = &self.slots[id.index].node;
            node.requestPaint();
            node.requestLayout();
            node.requestSemantics();
            current = self.slots[id.index].parent;
        }
    }
};

test "visibility survives paint and unchanged values leave the node idle" {
    const expect = @import("std").testing.expect;
    var node: Node = .{};
    try expect(node.takePaintRequest());
    node.setVisible(false);
    try expect(node.takePaintRequest());
    try expect(!node.visible);
    node.setVisible(false);
    try expect(!node.takePaintRequest());
}

test "fixed scene reports capacity exhaustion and preserves state" {
    const testing = @import("std").testing;
    var storage: Scene.FixedStorage(2) = .{};
    var scene: Scene = undefined;
    try scene.initFixed(storage.slots[0..]);
    defer scene.deinit();

    const first = try scene.create();
    const second = try scene.create();
    try testing.expectError(error.SceneFull, scene.create());

    try testing.expect(try scene.takePaintRequest(first));
    try scene.setVisible(first, false);
    try testing.expect(!(try scene.isVisible(first)));
    try testing.expect(try scene.takePaintRequest(first));
    try scene.setVisible(first, false);
    try testing.expect(!(try scene.takePaintRequest(first)));
    try testing.expect(try scene.isVisible(second));
    try testing.expect(try scene.takePaintRequest(second));
}

test "fixed storage accepts zero capacity" {
    const testing = @import("std").testing;
    var storage: Scene.FixedStorage(0) = .{};
    var scene: Scene = undefined;
    try scene.initFixed(storage.slots[0..]);
    defer scene.deinit();
    try testing.expectError(error.SceneFull, scene.create());
}

test "growable scene keeps IDs valid across storage relocation" {
    const testing = @import("std").testing;
    var scene: Scene = undefined;
    scene.initGrowable(testing.allocator);
    defer scene.deinit();

    var ids: [20]NodeId = undefined;
    for (&ids) |*id| id.* = try scene.create();
    for (&ids, 0..) |*id, index| {
        try scene.setVisible(id.*, index % 2 == 0);
    }
    for (ids, 0..) |id, index| {
        try testing.expect((try scene.isVisible(id)) == (index % 2 == 0));
        _ = try scene.takePaintRequest(id);
    }
    for (ids) |id| try testing.expect(!(try scene.takePaintRequest(id)));
}

fn exerciseAllocationFailures(allocator: std.mem.Allocator) !void {
    const testing = @import("std").testing;
    var scene: Scene = undefined;
    scene.initGrowable(allocator);
    defer scene.deinit();

    var previous: ?NodeId = null;
    for (0..17) |_| {
        const id = try scene.create();
        const expected_parent = previous;
        if (expected_parent) |parent_id| try scene.appendChild(parent_id, id);
        previous = id;
        try testing.expect(try scene.isVisible(id));
        if (expected_parent) |parent_id| {
            try testing.expect((try scene.parent(id)).?.eql(parent_id));
        } else {
            try testing.expect((try scene.parent(id)) == null);
        }
    }
}

test "growable scene unwinds allocation failure and teardown is leak free" {
    try @import("std").testing.checkAllAllocationFailures(
        @import("std").testing.allocator,
        exerciseAllocationFailures,
        .{},
    );
}

test "destroying a node expires its ID before reusing the slot" {
    const testing = @import("std").testing;
    var scene: Scene = undefined;
    scene.initGrowable(testing.allocator);
    defer scene.deinit();

    const old = try scene.create();
    try scene.destroy(old);
    try testing.expectError(error.StaleNode, scene.isVisible(old));
    try testing.expectError(error.StaleNode, scene.setVisible(old, false));
    try testing.expectError(error.StaleNode, scene.destroy(old));

    const replacement = try scene.create();
    try testing.expect(replacement.index == old.index);
    try testing.expect(replacement.generation != old.generation);
    try testing.expectError(error.StaleNode, scene.isVisible(old));
    try testing.expect(try scene.isVisible(replacement));
}

test "exhausted generations retire slots instead of reviving old IDs" {
    const testing = @import("std").testing;
    var scene: Scene = undefined;
    scene.initGrowable(testing.allocator);
    defer scene.deinit();

    const created = try scene.create();
    scene.slots[created.index].generation = std.math.maxInt(u32);
    const retiring: NodeId = .{ .scene = created.scene, .index = created.index, .generation = std.math.maxInt(u32) };
    try scene.destroy(retiring);

    try testing.expectError(error.StaleNode, scene.isVisible(retiring));
    const replacement = try scene.create();
    try testing.expect(replacement.index != retiring.index);
    try testing.expectError(error.StaleNode, scene.isVisible(retiring));
}

test "scenes reject IDs issued by another scene" {
    const testing = @import("std").testing;
    var first: Scene = undefined;
    first.initGrowable(testing.allocator);
    defer first.deinit();
    var second: Scene = undefined;
    second.initGrowable(testing.allocator);
    defer second.deinit();

    const a = try first.create();
    const b = try second.create();
    try testing.expect(a.index == b.index and a.generation == b.generation);
    try testing.expectError(error.ForeignNode, second.isVisible(a));
    try testing.expectError(error.ForeignNode, first.appendChild(a, b));
    try testing.expectError(error.ForeignNode, first.detach(b));
    try testing.expectError(error.ForeignNode, second.destroy(a));
    try testing.expect((try second.parent(b)) == null);
    try testing.expect(try first.isVisible(a));
}

test "hierarchy preserves sibling order and reparenting repairs links" {
    const testing = @import("std").testing;
    var scene: Scene = undefined;
    scene.initGrowable(testing.allocator);
    defer scene.deinit();

    const root = try scene.create();
    const a = try scene.create();
    const b = try scene.create();
    const c = try scene.create();
    try scene.appendChild(root, a);
    try scene.appendChild(root, b);
    try scene.appendChild(root, c);
    try testing.expect((try scene.firstChild(root)).?.eql(a));
    try testing.expect((try scene.nextSibling(a)).?.eql(b));
    try testing.expect((try scene.nextSibling(b)).?.eql(c));
    try testing.expect((try scene.nextSibling(c)) == null);
    try testing.expect((try scene.parent(c)).?.eql(root));

    try scene.appendChild(root, b);
    try testing.expect((try scene.nextSibling(a)).?.eql(b));
    try testing.expect((try scene.nextSibling(b)).?.eql(c));

    try scene.appendChild(a, b);
    try testing.expect((try scene.parent(b)).?.eql(a));
    try testing.expect((try scene.nextSibling(a)).?.eql(c));
    try testing.expect((try scene.nextSibling(b)) == null);
    try testing.expect((try scene.nextSibling(c)) == null);
    try testing.expect((try scene.firstChild(a)).?.eql(b));

    try scene.detach(b);
    try testing.expect((try scene.parent(b)) == null);
    try testing.expect((try scene.firstChild(a)) == null);
    try testing.expect((try scene.nextSibling(a)).?.eql(c));
}

test "failed reparenting leaves hierarchy unchanged" {
    const testing = @import("std").testing;
    var scene: Scene = undefined;
    scene.initGrowable(testing.allocator);
    defer scene.deinit();

    const root = try scene.create();
    const parent = try scene.create();
    const child = try scene.create();
    const grandchild = try scene.create();
    try scene.appendChild(root, parent);
    try scene.appendChild(parent, child);
    try scene.appendChild(child, grandchild);

    try testing.expectError(error.Cycle, scene.appendChild(child, parent));
    try testing.expectError(error.Cycle, scene.appendChild(child, child));
    try testing.expectError(error.Cycle, scene.appendChild(grandchild, parent));
    try testing.expect((try scene.parent(parent)).?.eql(root));
    try testing.expect((try scene.parent(child)).?.eql(parent));
    try testing.expect((try scene.parent(grandchild)).?.eql(child));
    try testing.expect((try scene.firstChild(root)).?.eql(parent));
    try testing.expect((try scene.firstChild(parent)).?.eql(child));
    try testing.expect((try scene.firstChild(child)).?.eql(grandchild));

    try scene.destroy(grandchild);
    try testing.expectError(error.StaleNode, scene.appendChild(child, grandchild));
    try testing.expect((try scene.parent(child)).?.eql(parent));
    try testing.expect((try scene.firstChild(child)) == null);
}

test "destroying a subtree expires descendants and invalidates ancestors" {
    const testing = @import("std").testing;
    var scene: Scene = undefined;
    scene.initGrowable(testing.allocator);
    defer scene.deinit();

    const root = try scene.create();
    const branch = try scene.create();
    const leaf = try scene.create();
    const sibling = try scene.create();
    try scene.appendChild(root, branch);
    try scene.appendChild(branch, leaf);
    try scene.appendChild(root, sibling);
    for ([_]NodeId{ root, branch, leaf, sibling }) |id| _ = try scene.takePaintRequest(id);

    try scene.destroy(branch);
    try testing.expectError(error.StaleNode, scene.isVisible(branch));
    try testing.expectError(error.StaleNode, scene.isVisible(leaf));
    try testing.expect(try scene.isVisible(root));
    try testing.expect(try scene.isVisible(sibling));
    try testing.expect(try scene.takePaintRequest(root));
    try testing.expect(!(try scene.takePaintRequest(sibling)));
    try testing.expect((try scene.firstChild(root)).?.eql(sibling));
    try testing.expect((try scene.nextSibling(sibling)) == null);
    try testing.expect((try scene.parent(sibling)).?.eql(root));

    try scene.destroy(root);
    try testing.expectError(error.StaleNode, scene.isVisible(root));
    try testing.expectError(error.StaleNode, scene.isVisible(sibling));
    const fresh = try scene.create();
    try testing.expect(try scene.isVisible(fresh));
    try testing.expect((try scene.parent(fresh)) == null);
}

test "detach keeps a live subtree intact for later destruction" {
    const testing = @import("std").testing;
    var scene: Scene = undefined;
    scene.initGrowable(testing.allocator);
    defer scene.deinit();

    const root = try scene.create();
    const child = try scene.create();
    const leaf = try scene.create();
    try scene.appendChild(root, child);
    try scene.appendChild(child, leaf);
    for ([_]NodeId{ root, child, leaf }) |id| _ = try scene.takePaintRequest(id);

    try scene.detach(child);
    try testing.expect(try scene.isVisible(child));
    try testing.expect(try scene.isVisible(leaf));
    try testing.expect((try scene.parent(child)) == null);
    try testing.expect((try scene.parent(leaf)).?.eql(child));
    try testing.expect(try scene.takePaintRequest(root));
    try testing.expect(!(try scene.takePaintRequest(child)));

    try scene.destroy(child);
    try testing.expectError(error.StaleNode, scene.isVisible(child));
    try testing.expectError(error.StaleNode, scene.isVisible(leaf));
    try testing.expect(try scene.isVisible(root));
}

test "node invalidation kinds are independent and coalesce" {
    const testing = @import("std").testing;
    var node: Node = .{};
    try testing.expect(node.takePaintRequest());
    try testing.expect(node.takeLayoutRequest());
    try testing.expect(node.takeSemanticsRequest());
    try testing.expect(!node.takePaintRequest());
    try testing.expect(!node.takeLayoutRequest());
    try testing.expect(!node.takeSemanticsRequest());

    node.requestLayout();
    node.requestLayout();
    try testing.expect(node.takeLayoutRequest());
    try testing.expect(!node.takeLayoutRequest());
    try testing.expect(!node.takePaintRequest());
    try testing.expect(!node.takeSemanticsRequest());

    node.requestSemantics();
    node.requestSemantics();
    try testing.expect(node.takeSemanticsRequest());
    try testing.expect(!node.takeSemanticsRequest());
    try testing.expect(!node.takePaintRequest());
    try testing.expect(!node.takeLayoutRequest());
}

test "scene invalidation kinds are independent and visibility is paint only" {
    const testing = @import("std").testing;
    var scene: Scene = undefined;
    scene.initGrowable(testing.allocator);
    defer scene.deinit();

    const id = try scene.create();
    try testing.expect(try scene.takePaintRequest(id));
    try testing.expect(try scene.takeLayoutRequest(id));
    try testing.expect(try scene.takeSemanticsRequest(id));

    try scene.setVisible(id, false);
    try testing.expect(try scene.takePaintRequest(id));
    try testing.expect(!(try scene.takeLayoutRequest(id)));
    try testing.expect(!(try scene.takeSemanticsRequest(id)));

    try scene.requestLayout(id);
    try scene.requestLayout(id);
    try testing.expect(try scene.takeLayoutRequest(id));
    try testing.expect(!(try scene.takeLayoutRequest(id)));
    try testing.expect(!(try scene.takePaintRequest(id)));
    try testing.expect(!(try scene.takeSemanticsRequest(id)));

    try scene.requestSemantics(id);
    try scene.requestSemantics(id);
    try testing.expect(try scene.takeSemanticsRequest(id));
    try testing.expect(!(try scene.takeSemanticsRequest(id)));
    try testing.expect(!(try scene.takePaintRequest(id)));
    try testing.expect(!(try scene.takeLayoutRequest(id)));
}

test "structural edits invalidate all kinds on affected ancestors" {
    const testing = @import("std").testing;
    var scene: Scene = undefined;
    scene.initGrowable(testing.allocator);
    defer scene.deinit();

    const root = try scene.create();
    const child = try scene.create();
    const other = try scene.create();
    for ([_]NodeId{ root, child, other }) |id| {
        _ = try scene.takePaintRequest(id);
        _ = try scene.takeLayoutRequest(id);
        _ = try scene.takeSemanticsRequest(id);
    }

    try scene.appendChild(root, child);
    try testing.expect(try scene.takePaintRequest(root));
    try testing.expect(try scene.takeLayoutRequest(root));
    try testing.expect(try scene.takeSemanticsRequest(root));
    try testing.expect(!(try scene.takePaintRequest(child)));
    try testing.expect(!(try scene.takeLayoutRequest(child)));
    try testing.expect(!(try scene.takeSemanticsRequest(child)));

    try scene.appendChild(root, child);
    try testing.expect(!(try scene.takePaintRequest(root)));
    try testing.expect(!(try scene.takeLayoutRequest(root)));
    try testing.expect(!(try scene.takeSemanticsRequest(root)));

    try scene.detach(child);
    try testing.expect(try scene.takePaintRequest(root));
    try testing.expect(try scene.takeLayoutRequest(root));
    try testing.expect(try scene.takeSemanticsRequest(root));

    try scene.appendChild(root, child);
    for ([_]NodeId{ root, child }) |id| {
        _ = try scene.takePaintRequest(id);
        _ = try scene.takeLayoutRequest(id);
        _ = try scene.takeSemanticsRequest(id);
    }
    try scene.appendChild(other, child);
    for ([_]NodeId{ root, other }) |id| {
        try testing.expect(try scene.takePaintRequest(id));
        try testing.expect(try scene.takeLayoutRequest(id));
        try testing.expect(try scene.takeSemanticsRequest(id));
    }

    try scene.destroy(other);
    try testing.expectError(error.StaleNode, scene.takePaintRequest(child));
    try testing.expect(!(try scene.takePaintRequest(root)));
    try testing.expect(!(try scene.takeLayoutRequest(root)));
    try testing.expect(!(try scene.takeSemanticsRequest(root)));
}
