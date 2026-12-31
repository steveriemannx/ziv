//! Deterministic retained box layout.
//!
//! Geometry is expressed in logical units (the same units as the root size
//! passed to `Layout.layout`). Device pixel ratio does not affect layout; a
//! host scales committed geometry uniformly when painting.
//!
//! The module is headless, platform independent and independent of the scene.
//! A `Layout` owns retained nodes addressed by `NodeId` indices, so a caller
//! can later associate scene nodes or indices with layout nodes without
//! coupling either module.
//!
//! Layout tree model:
//! - Sizes use border-box semantics: fixed and percentage sizes include
//!   padding. Margins are outside the border box.
//! - A leaf node (no children) derives automatic axes from its `content_size`
//!   (for example text metrics) plus padding. A container derives automatic
//!   axes from its children and ignores its own `content_size`.
//! - Percentages resolve against the parent's definite content box. When a
//!   parent axis is automatic (content derived), percentages on that axis are
//!   treated as automatic.
//! - `flex(weight)` is meaningful only on the parent's main axis. Flexible
//!   children start from their intrinsic/content size and share positive free
//!   space by weight. Negative free space shrinks flexible children
//!   proportionally to their base size down to zero. On the cross axis a flex
//!   size is treated as automatic.
//! - The root always fills the sanitized root size passed to `layout`.
//! - Negative, NaN and infinite lengths are treated defensively as zero.

const std = @import("std");
const geometry = @import("geometry.zig");

pub const Point = geometry.Point;
pub const Size = geometry.Size;
pub const Edges = geometry.Edges;
pub const Rect = geometry.Rect;

/// Main-axis direction for a container's children.
pub const Direction = enum { row, column };

/// How one axis of a node is sized.
///
/// `percent` is a percentage of the parent's definite content size on that
/// axis. `flex` takes part in main-axis distribution in the parent and acts
/// like `auto` elsewhere.
pub const Sizing = union(enum) {
    auto,
    fixed: f32,
    percent: f32,
    flex: f32,
};

/// Layout properties of a node. Defaults are a row container with automatic
/// sizes, zero spacing and no clipping.
///
/// `clip` clips descendants to this node's content box. Padding insets the
/// content box; margins add outer space around the node; `gap` separates
/// adjacent children along the main axis.
pub const Style = struct {
    direction: Direction = .row,
    width: Sizing = .auto,
    height: Sizing = .auto,
    padding: Edges = .{},
    margin: Edges = .{},
    gap: f32 = 0,
    clip: bool = false,
};

/// Index handle for a node owned by a `Layout`. Indices remain valid across
/// node creation; raw `*Node` pointers do not.
pub const NodeId = struct {
    index: usize,

    /// Value equality for two handles.
    pub fn eql(self: NodeId, other: NodeId) bool {
        return self.index == other.index;
    }
};

/// One retained layout node.
///
/// `style` and `content_size` are caller inputs. `rect`, `content_rect`,
/// `clip` and `resolved_size` are committed results after a layout run.
/// Treat all fields as read-only: mutate through `Layout` methods so the cache
/// is invalidated. `Layout` owns all nodes it stores.
pub const Node = struct {
    style: Style = .{},
    content_size: Size = .{},
    parent: ?NodeId = null,
    first_child: ?NodeId = null,
    last_child: ?NodeId = null,
    next_sibling: ?NodeId = null,

    resolved_size: Size = .{},
    rect: Rect = .{},
    content_rect: Rect = .{},
    clip: Rect = .{},

    cache: Cache = .{},
};

const Cache = struct {
    resolve_key: ResolveKey = .{},
    has_resolve_cache: bool = false,
    resolve_generation: u64 = 0,
    needs_arrange: bool = true,
    arrange_key: ArrangeKey = .{},
    has_arrange_cache: bool = false,
    dirty: bool = true,
};

const Basis = struct {
    width: f32 = 0,
    height: f32 = 0,
    width_definite: bool = false,
    height_definite: bool = false,

    fn sanitized(self: Basis) Basis {
        return .{
            .width = nonNegative(self.width),
            .height = nonNegative(self.height),
            .width_definite = self.width_definite,
            .height_definite = self.height_definite,
        };
    }
};

const Forced = struct {
    width: ?f32 = null,
    height: ?f32 = null,

    fn sanitized(self: Forced) Forced {
        return .{
            .width = if (self.width) |v| nonNegative(v) else null,
            .height = if (self.height) |v| nonNegative(v) else null,
        };
    }
};

const ResolveKey = struct {
    basis: Basis = .{},
    forced: Forced = .{},

    fn eql(self: ResolveKey, other: ResolveKey) bool {
        return self.basis.width == other.basis.width and
            self.basis.height == other.basis.height and
            self.basis.width_definite == other.basis.width_definite and
            self.basis.height_definite == other.basis.height_definite and
            optionalF32Eql(self.forced.width, other.forced.width) and
            optionalF32Eql(self.forced.height, other.forced.height);
    }
};

const ArrangeKey = struct {
    origin: Point = .{},
    inherited_clip: Rect = .{},
    size: Size = .{},

    fn eql(self: ArrangeKey, other: ArrangeKey) bool {
        return self.origin.eql(other.origin) and
            self.inherited_clip.eql(other.inherited_clip) and
            self.size.eql(other.size);
    }
};

/// Result of one `Layout.layout` call.
pub const LayoutResult = struct {
    /// True when any committed node geometry (rect, content rect or clip)
    /// differs from the previously committed geometry. The first layout of a
    /// node counts as a change.
    changed: bool = false,
    /// Number of size-resolution computations performed; cached subtrees are
    /// not counted.
    resolved_nodes: usize = 0,
    /// Number of arrangement computations performed; skipped subtrees are not
    /// counted.
    arranged_nodes: usize = 0,
};

/// Errors from creating a node.
pub const CreateError = error{ OutOfMemory, LayoutFull };

/// Errors from editing the tree.
pub const TreeError = error{ InvalidNode, SelfParent, AlreadyHasParent, Cycle };

/// Retained layout tree and its geometry cache.
///
/// Allocator ownership:
/// - `init` stores the caller's allocator and owns the node array; call
///   `deinit` to release it. `createNode` is the only allocating operation and
///   propagates `error.OutOfMemory`.
/// - `initFixed` borrows the caller's node slice and never allocates; growing
///   past its capacity returns `error.LayoutFull`, and `deinit` leaves the
///   caller's slice untouched.
///
/// `layout` performs no allocations. Nodes are stored contiguously, so
/// `createNode` may invalidate raw `*Node` pointers, but `NodeId` handles stay
/// valid.
pub const Layout = struct {
    allocator: ?std.mem.Allocator = null,
    nodes: std.ArrayList(Node) = .empty,
    generation: u64 = 0,
    has_root_input: bool = false,
    root_input: Size = .{},
    resolved_count: usize = 0,
    arranged_count: usize = 0,
    last_result: LayoutResult = .{},
    last_changed: bool = false,

    /// Create a growable layout with a root node. The layout owns the node
    /// array allocated from `allocator`; release it with `deinit`.
    pub fn init(allocator: std.mem.Allocator, root_style: Style) error{OutOfMemory}!Layout {
        var nodes: std.ArrayList(Node) = .empty;
        errdefer nodes.deinit(allocator);
        try nodes.append(allocator, freshNode(root_style, .{}));
        return .{
            .allocator = allocator,
            .nodes = nodes,
        };
    }

    /// Create a fixed-capacity layout in caller-owned storage. The slice is
    /// borrowed until the caller releases it; `deinit` does not free it.
    /// Returns `error.LayoutFull` when `buffer` cannot hold the root node.
    pub fn initFixed(buffer: []Node, root_style: Style) error{LayoutFull}!Layout {
        if (buffer.len == 0) return error.LayoutFull;
        var nodes = std.ArrayList(Node).initBuffer(buffer);
        nodes.appendAssumeCapacity(freshNode(root_style, .{}));
        return .{ .allocator = null, .nodes = nodes };
    }

    /// Release allocator-owned storage. For fixed-capacity layouts this only
    /// resets the layout and leaves caller storage intact.
    pub fn deinit(self: *Layout) void {
        if (self.allocator) |gpa| self.nodes.deinit(gpa);
        self.* = undefined;
    }

    /// Handle of the root node created by `init` or `initFixed`.
    pub fn root(self: *const Layout) NodeId {
        std.debug.assert(self.nodes.items.len > 0);
        return .{ .index = 0 };
    }

    /// Create an unparented node. May allocate in growable mode. Returns
    /// `error.LayoutFull` without changing the layout when fixed storage is
    /// full.
    pub fn createNode(self: *Layout, style: Style, content_size: Size) CreateError!NodeId {
        const index = self.nodes.items.len;
        if (index > std.math.maxInt(u32)) return error.OutOfMemory;
        const fresh = freshNode(style, content_size);
        if (self.allocator) |gpa| {
            try self.nodes.append(gpa, fresh);
        } else {
            if (self.nodes.items.len == self.nodes.capacity) return error.LayoutFull;
            self.nodes.appendAssumeCapacity(fresh);
        }
        return .{ .index = index };
    }

    /// Append `child` as the last child of `parent`, preserving sibling order.
    /// On error the tree is unchanged. Both nodes must be unparented; a node
    /// cannot be appended twice, to itself, or to one of its descendants.
    pub fn appendChild(self: *Layout, parent: NodeId, child: NodeId) TreeError!void {
        if (!self.contains(parent) or !self.contains(child)) return error.InvalidNode;
        if (parent.eql(child)) return error.SelfParent;
        if (self.nodes.items[child.index].parent != null) return error.AlreadyHasParent;
        var cursor: ?NodeId = parent;
        while (cursor) |id| {
            if (id.eql(child)) return error.Cycle;
            cursor = self.nodes.items[id.index].parent;
        }

        if (self.nodes.items[parent.index].last_child) |last| {
            self.nodes.items[last.index].next_sibling = child;
        } else {
            self.nodes.items[parent.index].first_child = child;
        }
        self.nodes.items[parent.index].last_child = child;
        const child_node = &self.nodes.items[child.index];
        child_node.parent = parent;
        child_node.next_sibling = null;
        child_node.cache.dirty = true;
        child_node.cache.needs_arrange = true;
        self.markDirty(parent);
    }

    /// Unlinks `id` from its parent while preserving the node and its subtree.
    ///
    /// The former parent and its ancestors are marked dirty so the next
    /// `layout` call closes the gap and reports changed geometry. The detached
    /// node keeps its own parent/child links intact below it and its committed
    /// geometry is left untouched until it is reattached or otherwise edited.
    /// Detaching an already unparented node is a no-op. This never frees node
    /// storage: fixed-capacity layout slots are not recycled.
    pub fn detach(self: *Layout, id: NodeId) error{InvalidNode}!void {
        if (!self.contains(id)) return error.InvalidNode;
        const target = &self.nodes.items[id.index];
        const parent = target.parent orelse return;
        const parent_node = &self.nodes.items[parent.index];

        var previous: ?NodeId = null;
        var cursor = parent_node.first_child;
        while (cursor) |child_id| : ({
            previous = cursor;
            cursor = self.nodes.items[child_id.index].next_sibling;
        }) {
            if (!child_id.eql(id)) continue;
            if (previous) |prev_id| {
                self.nodes.items[prev_id.index].next_sibling = target.next_sibling;
            } else {
                parent_node.first_child = target.next_sibling;
            }
            if (parent_node.last_child) |last_id| {
                if (last_id.eql(id)) parent_node.last_child = previous;
            }
            target.parent = null;
            target.next_sibling = null;
            break;
        }
        self.markDirty(parent);
    }

    /// Replace a node's style and invalidate the node and its ancestors.
    pub fn setStyle(self: *Layout, id: NodeId, style: Style) void {
        self.nodes.items[id.index].style = style;
        self.markDirty(id);
    }

    /// Replace a node's intrinsic/content size (used for automatic leaf axes)
    /// and invalidate the node and its ancestors.
    pub fn setContentSize(self: *Layout, id: NodeId, content_size: Size) void {
        self.nodes.items[id.index].content_size = content_size;
        self.markDirty(id);
    }

    /// Mark `id` and its ancestors dirty so the next `layout` recomputes them
    /// and reports geometry changes.
    pub fn markDirty(self: *Layout, id: NodeId) void {
        var cursor: ?NodeId = id;
        while (cursor) |current| {
            const current_node = &self.nodes.items[current.index];
            current_node.cache.dirty = true;
            current_node.cache.needs_arrange = true;
            cursor = current_node.parent;
        }
    }

    /// Read-only access to a node. The pointer is invalidated by `createNode`.
    pub fn node(self: *const Layout, id: NodeId) *const Node {
        return &self.nodes.items[id.index];
    }

    /// Committed border-box rectangle of a node.
    pub fn rect(self: *const Layout, id: NodeId) Rect {
        return self.nodes.items[id.index].rect;
    }

    /// Committed content-box rectangle of a node (border box inset by
    /// sanitized padding).
    pub fn contentRect(self: *const Layout, id: NodeId) Rect {
        return self.nodes.items[id.index].content_rect;
    }

    /// Committed visible clip rectangle: the node's border box intersected
    /// with all ancestor clipping. Empty when fully clipped.
    pub fn clipRect(self: *const Layout, id: NodeId) Rect {
        return self.nodes.items[id.index].clip;
    }

    /// Committed resolved border-box size of a node.
    pub fn resolvedSize(self: *const Layout, id: NodeId) Size {
        return self.nodes.items[id.index].resolved_size;
    }

    /// Whether the most recent `layout` call changed committed geometry.
    pub fn changed(self: *const Layout) bool {
        return self.last_changed;
    }

    /// Full result of the most recent `layout` call.
    pub fn lastResult(self: *const Layout) LayoutResult {
        return self.last_result;
    }

    /// Resolve constraints and commit geometry at `root_size`, returning
    /// whether geometry changed. No allocations are performed.
    ///
    /// When the root size is unchanged and the tree is clean, this returns
    /// immediately without traversing any node. Otherwise dirty branches are
    /// recomputed while clean subtrees with matching inputs reuse cached
    /// results.
    pub fn layout(self: *Layout, root_size: Size) LayoutResult {
        const size = sanitizeSize(root_size);
        const root_id = NodeId{ .index = 0 };
        const root_node = &self.nodes.items[0];

        if (!root_node.cache.dirty and self.has_root_input and self.root_input.eql(size)) {
            self.last_result = .{};
            self.last_changed = false;
            return self.last_result;
        }

        if (!self.has_root_input or !self.root_input.eql(size)) {
            self.root_input = size;
            self.has_root_input = true;
            self.markDirty(root_id);
        }

        self.generation += 1;
        self.resolved_count = 0;
        self.arranged_count = 0;

        const resolved = self.resolveNode(root_id, .{}, .{ .width = size.width, .height = size.height });
        const root_rect = Rect{
            .x = 0,
            .y = 0,
            .width = resolved.width,
            .height = resolved.height,
        };
        const geometry_changed = self.arrangeNode(root_id, .{ .x = 0, .y = 0 }, root_rect);

        self.last_result = .{
            .changed = geometry_changed,
            .resolved_nodes = self.resolved_count,
            .arranged_nodes = self.arranged_count,
        };
        self.last_changed = geometry_changed;
        return self.last_result;
    }

    fn contains(self: *const Layout, id: NodeId) bool {
        return id.index < self.nodes.items.len;
    }

    fn resolveNode(self: *Layout, id: NodeId, basis_in: Basis, forced_in: Forced) Size {
        const basis = basis_in.sanitized();
        const forced = forced_in.sanitized();
        const key = ResolveKey{ .basis = basis, .forced = forced };

        const target = &self.nodes.items[id.index];
        const cached = target.cache.has_resolve_cache and target.cache.resolve_key.eql(key);
        if (cached and (!target.cache.dirty or target.cache.resolve_generation == self.generation)) {
            target.cache.resolve_generation = self.generation;
            return target.resolved_size;
        }
        self.resolved_count += 1;

        const style = target.style;
        const padding = sanitizeEdges(style.padding);
        const is_row = style.direction == .row;

        const width_known = resolveKnown(forced.width, style.width, basis.width, basis.width_definite);
        const height_known = resolveKnown(forced.height, style.height, basis.height, basis.height_definite);

        const child_basis = Basis{
            .width = if (width_known) |w| @max(0, w - padding.horizontal()) else 0,
            .height = if (height_known) |h| @max(0, h - padding.vertical()) else 0,
            .width_definite = width_known != null,
            .height_definite = height_known != null,
        };

        var content_width: f32 = 0;
        var content_height: f32 = 0;

        if (target.first_child == null) {
            if (width_known == null) content_width = nonNegative(target.content_size.width);
            if (height_known == null) content_height = nonNegative(target.content_size.height);
        } else {
            const gap = nonNegative(style.gap);
            const child_count = self.resolveChildrenBase(id, child_basis);
            const gap_total = if (child_count > 1) gap * @as(f32, @floatFromInt(child_count - 1)) else 0;

            const main_known = if (is_row) width_known else height_known;
            if (main_known) |main_size| {
                const pad_main = if (is_row) padding.horizontal() else padding.vertical();
                const content_main = @max(0, main_size - pad_main);
                self.distributeFlex(id, child_basis, is_row, content_main, gap_total);
            }

            var sum_main: f32 = 0;
            var max_cross: f32 = 0;
            var child_opt = target.first_child;
            while (child_opt) |child_id| {
                const child = &self.nodes.items[child_id.index];
                const margin = sanitizeEdges(child.style.margin);
                const outer_w = child.resolved_size.width + margin.horizontal();
                const outer_h = child.resolved_size.height + margin.vertical();
                if (is_row) {
                    sum_main += outer_w;
                    max_cross = @max(max_cross, outer_h);
                } else {
                    sum_main += outer_h;
                    max_cross = @max(max_cross, outer_w);
                }
                child_opt = child.next_sibling;
            }
            const final_main = sum_main + gap_total;
            if (is_row) {
                if (width_known == null) content_width = final_main;
                if (height_known == null) content_height = max_cross;
            } else {
                if (width_known == null) content_width = max_cross;
                if (height_known == null) content_height = final_main;
            }
        }

        const width = width_known orelse content_width + padding.horizontal();
        const height = height_known orelse content_height + padding.vertical();
        const size = Size{
            .width = finiteNonNegative(width),
            .height = finiteNonNegative(height),
        };

        target.resolved_size = size;
        target.cache.resolve_key = key;
        target.cache.has_resolve_cache = true;
        target.cache.resolve_generation = self.generation;
        target.cache.needs_arrange = true;
        return size;
    }

    /// Resolve each child at its base (intrinsic) size and return child count.
    fn resolveChildrenBase(self: *Layout, id: NodeId, child_basis: Basis) usize {
        var count: usize = 0;
        var child_opt = self.nodes.items[id.index].first_child;
        while (child_opt) |child_id| : (child_opt = self.nodes.items[child_id.index].next_sibling) {
            _ = self.resolveNode(child_id, child_basis, .{});
            count += 1;
        }
        return count;
    }

    fn distributeFlex(
        self: *Layout,
        id: NodeId,
        child_basis: Basis,
        is_row: bool,
        content_main: f32,
        gap_total: f32,
    ) void {
        var total_weight: f32 = 0;
        var base_occupied: f32 = 0;
        var flex_base_sum: f32 = 0;

        var child_opt = self.nodes.items[id.index].first_child;
        while (child_opt) |child_id| : (child_opt = self.nodes.items[child_id.index].next_sibling) {
            const child = &self.nodes.items[child_id.index];
            const margin = sanitizeEdges(child.style.margin);
            const main_size = if (is_row) child.resolved_size.width else child.resolved_size.height;
            const margin_main = if (is_row) margin.horizontal() else margin.vertical();
            base_occupied += main_size + margin_main;

            const weight = flexWeight(child.style, is_row);
            if (weight > 0) {
                total_weight += weight;
                flex_base_sum += main_size;
            }
        }

        if (total_weight <= 0) return;
        const free = content_main - (base_occupied + gap_total);

        if (free > 0) {
            child_opt = self.nodes.items[id.index].first_child;
            while (child_opt) |child_id| : (child_opt = self.nodes.items[child_id.index].next_sibling) {
                const child = &self.nodes.items[child_id.index];
                const weight = flexWeight(child.style, is_row);
                if (weight <= 0) continue;
                const base = if (is_row) child.resolved_size.width else child.resolved_size.height;
                const grown = finiteNonNegative(base + free * (weight / total_weight));
                _ = self.resolveNode(child_id, child_basis, forcedMain(is_row, grown));
            }
        } else if (free < 0 and flex_base_sum > 0) {
            const fraction = @min(@as(f32, 1), (-free) / flex_base_sum);
            child_opt = self.nodes.items[id.index].first_child;
            while (child_opt) |child_id| : (child_opt = self.nodes.items[child_id.index].next_sibling) {
                const child = &self.nodes.items[child_id.index];
                const weight = flexWeight(child.style, is_row);
                if (weight <= 0) continue;
                const base = if (is_row) child.resolved_size.width else child.resolved_size.height;
                const shrunk = finiteNonNegative(base * (1 - fraction));
                _ = self.resolveNode(child_id, child_basis, forcedMain(is_row, shrunk));
            }
        }
    }

    fn arrangeNode(self: *Layout, id: NodeId, origin: Point, inherited_clip: Rect) bool {
        const target = &self.nodes.items[id.index];
        const key = ArrangeKey{
            .origin = origin,
            .inherited_clip = inherited_clip,
            .size = target.resolved_size,
        };
        if (!target.cache.needs_arrange and target.cache.has_arrange_cache and target.cache.arrange_key.eql(key)) {
            return false;
        }
        self.arranged_count += 1;

        const padding = sanitizeEdges(target.style.padding);
        const border_rect = Rect{
            .x = origin.x,
            .y = origin.y,
            .width = finiteNonNegative(target.resolved_size.width),
            .height = finiteNonNegative(target.resolved_size.height),
        };
        const content_rect = border_rect.inset(padding);
        const clip = intersectOrEmpty(border_rect, inherited_clip);

        var geometry_changed = !target.cache.has_arrange_cache or
            !target.rect.eql(border_rect) or
            !target.content_rect.eql(content_rect) or
            !target.clip.eql(clip);

        target.rect = border_rect;
        target.content_rect = content_rect;
        target.clip = clip;
        target.cache.arrange_key = key;
        target.cache.has_arrange_cache = true;
        target.cache.needs_arrange = false;
        target.cache.dirty = false;

        const child_clip = if (target.style.clip)
            intersectOrEmpty(inherited_clip, content_rect)
        else
            inherited_clip;
        const gap = nonNegative(target.style.gap);
        const is_row = target.style.direction == .row;
        var cursor: f32 = if (is_row) content_rect.x else content_rect.y;

        var child_opt = target.first_child;
        while (child_opt) |child_id| : (child_opt = self.nodes.items[child_id.index].next_sibling) {
            const child = &self.nodes.items[child_id.index];
            const margin = sanitizeEdges(child.style.margin);
            const child_size = child.resolved_size;
            const child_origin: Point = if (is_row)
                .{ .x = cursor + margin.left, .y = content_rect.y + margin.top }
            else
                .{ .x = content_rect.x + margin.left, .y = cursor + margin.top };

            if (is_row) {
                cursor = child_origin.x + child_size.width + margin.right + gap;
            } else {
                cursor = child_origin.y + child_size.height + margin.bottom + gap;
            }
            if (self.arrangeNode(child_id, child_origin, child_clip)) geometry_changed = true;
        }
        return geometry_changed;
    }
};

fn freshNode(style: Style, content_size: Size) Node {
    return .{
        .style = style,
        .content_size = content_size,
        .cache = .{},
    };
}

fn resolveKnown(forced: ?f32, sizing: Sizing, basis: f32, basis_definite: bool) ?f32 {
    if (forced) |value| return nonNegative(value);
    return switch (sizing) {
        .auto, .flex => null,
        .fixed => |value| nonNegative(value),
        .percent => |percent| if (basis_definite)
            finiteNonNegative(basis * nonNegative(percent) / 100)
        else
            null,
    };
}

fn flexWeight(style: Style, is_row: bool) f32 {
    const sizing = if (is_row) style.width else style.height;
    return switch (sizing) {
        .flex => |weight| nonNegative(weight),
        else => 0,
    };
}

fn forcedMain(is_row: bool, main_size: f32) Forced {
    return if (is_row) .{ .width = main_size } else .{ .height = main_size };
}

fn nonNegative(value: f32) f32 {
    if (!std.math.isFinite(value)) return 0;
    return if (value > 0) value else 0;
}

fn finiteNonNegative(value: f32) f32 {
    if (!std.math.isFinite(value)) return 0;
    return if (value > 0) value else 0;
}

fn sanitizeSize(size: Size) Size {
    return .{
        .width = nonNegative(size.width),
        .height = nonNegative(size.height),
    };
}

fn sanitizeEdges(edges: Edges) Edges {
    return .{
        .top = nonNegative(edges.top),
        .right = nonNegative(edges.right),
        .bottom = nonNegative(edges.bottom),
        .left = nonNegative(edges.left),
    };
}

fn optionalF32Eql(a: ?f32, b: ?f32) bool {
    if (a) |av| {
        if (b) |bv| return av == bv;
        return false;
    }
    return b == null;
}

fn intersectOrEmpty(a: Rect, b: Rect) Rect {
    if (a.intersection(b)) |intersection| return intersection;
    return .{
        .x = @max(a.x, b.x),
        .y = @max(a.y, b.y),
        .width = 0,
        .height = 0,
    };
}

const testing = std.testing;

fn expectApprox(actual: f32, expected: f32) !void {
    try testing.expect(@abs(actual - expected) <= 1e-4);
}

fn expectRectApprox(actual: Rect, expected: Rect) !void {
    try expectApprox(actual.x, expected.x);
    try expectApprox(actual.y, expected.y);
    try expectApprox(actual.width, expected.width);
    try expectApprox(actual.height, expected.height);
}

test "nested row and column layout with fixed, percent and flex sizes" {
    var layout = try Layout.init(testing.allocator, .{ .direction = .row });
    defer layout.deinit();
    const root = layout.root();

    const sidebar = try layout.createNode(.{
        .width = .{ .fixed = 80 },
        .height = .{ .percent = 100 },
    }, .{});
    try layout.appendChild(root, sidebar);

    const main = try layout.createNode(.{
        .direction = .column,
        .width = .{ .fixed = 220 },
        .height = .{ .fixed = 200 },
        .padding = Edges.all(5),
        .gap = 10,
    }, .{});
    try layout.appendChild(root, main);

    const header = try layout.createNode(.{
        .width = .{ .percent = 100 },
        .height = .{ .fixed = 30 },
    }, .{});
    try layout.appendChild(main, header);

    const body = try layout.createNode(.{
        .width = .{ .percent = 100 },
        .height = .{ .flex = 1 },
    }, .{ .width = 0, .height = 20 });
    try layout.appendChild(main, body);

    const result = layout.layout(.{ .width = 300, .height = 200 });
    try testing.expect(result.changed);

    try expectRectApprox(layout.rect(root), .{ .x = 0, .y = 0, .width = 300, .height = 200 });
    try expectRectApprox(layout.rect(sidebar), .{ .x = 0, .y = 0, .width = 80, .height = 200 });
    try expectRectApprox(layout.rect(main), .{ .x = 80, .y = 0, .width = 220, .height = 200 });
    try expectRectApprox(layout.contentRect(main), .{ .x = 85, .y = 5, .width = 210, .height = 190 });
    try expectRectApprox(layout.rect(header), .{ .x = 85, .y = 5, .width = 210, .height = 30 });
    try expectRectApprox(layout.rect(body), .{ .x = 85, .y = 45, .width = 210, .height = 150 });
    try testing.expectEqual(@as(f32, 150), layout.rect(body).height);
}

test "padding, margin and gap placement and auto container extents" {
    var layout = try Layout.init(testing.allocator, .{
        .direction = .row,
        .padding = .{ .top = 10, .right = 20, .bottom = 30, .left = 5 },
        .gap = 7,
    });
    defer layout.deinit();
    const root = layout.root();

    const a = try layout.createNode(.{
        .width = .{ .fixed = 50 },
        .height = .{ .fixed = 20 },
        .margin = .{ .top = 1, .right = 2, .bottom = 3, .left = 4 },
    }, .{});
    const b = try layout.createNode(.{
        .width = .{ .fixed = 40 },
        .height = .{ .fixed = 20 },
    }, .{});
    try layout.appendChild(root, a);
    try layout.appendChild(root, b);

    _ = layout.layout(.{ .width = 300, .height = 100 });
    try expectRectApprox(layout.contentRect(root), .{ .x = 5, .y = 10, .width = 275, .height = 60 });
    try expectRectApprox(layout.rect(a), .{ .x = 9, .y = 11, .width = 50, .height = 20 });
    try expectRectApprox(layout.rect(b), .{ .x = 68, .y = 10, .width = 40, .height = 20 });

    var auto_layout = try Layout.init(testing.allocator, .{ .direction = .column });
    defer auto_layout.deinit();
    const auto_root = auto_layout.root();
    const box = try auto_layout.createNode(.{
        .direction = .column,
        .padding = Edges.all(2),
        .gap = 3,
    }, .{});
    const box_a = try auto_layout.createNode(.{
        .width = .{ .fixed = 10 },
        .height = .{ .fixed = 5 },
        .margin = .{ .left = 1, .right = 2 },
    }, .{});
    const box_b = try auto_layout.createNode(.{
        .width = .{ .fixed = 20 },
        .height = .{ .fixed = 5 },
        .margin = .{ .left = 3 },
    }, .{});
    try auto_layout.appendChild(auto_root, box);
    try auto_layout.appendChild(box, box_a);
    try auto_layout.appendChild(box, box_b);

    _ = auto_layout.layout(.{ .width = 200, .height = 200 });
    try expectRectApprox(auto_layout.rect(box), .{ .x = 0, .y = 0, .width = 27, .height = 17 });
    try expectRectApprox(auto_layout.rect(box_a), .{ .x = 3, .y = 2, .width = 10, .height = 5 });
    try expectRectApprox(auto_layout.rect(box_b), .{ .x = 5, .y = 10, .width = 20, .height = 5 });
}

test "flex distribution uses intrinsic base, weights, margins and gap" {
    var layout = try Layout.init(testing.allocator, .{ .direction = .row, .gap = 6 });
    defer layout.deinit();
    const root = layout.root();

    const a = try layout.createNode(.{ .width = .{ .flex = 1 }, .height = .{ .fixed = 10 } }, .{});
    const b = try layout.createNode(.{ .width = .{ .flex = 2 }, .height = .{ .fixed = 10 } }, .{});
    const c = try layout.createNode(.{ .width = .{ .flex = 1 }, .height = .{ .fixed = 10 } }, .{});
    try layout.appendChild(root, a);
    try layout.appendChild(root, b);
    try layout.appendChild(root, c);

    // Parent content width 300, two gaps of 6 => 288 distributed as 1:2:1.
    _ = layout.layout(.{ .width = 300, .height = 100 });
    try expectApprox(layout.rect(a).width, 72);
    try expectApprox(layout.rect(b).width, 144);
    try expectApprox(layout.rect(c).width, 72);
    try expectApprox(layout.rect(a).x, 0);
    try expectApprox(layout.rect(b).x, 78);
    try expectApprox(layout.rect(c).x, 228);

    // Intrinsic bases are preserved before sharing free space; margins consume
    // space; overflow shrinks flexible items proportionally to base size.
    var intrinsic = try Layout.init(testing.allocator, .{ .direction = .row });
    defer intrinsic.deinit();
    const iroot = intrinsic.root();
    const base1 = try intrinsic.createNode(.{
        .width = .{ .flex = 1 },
        .height = .{ .fixed = 10 },
        .margin = Edges.all(5),
    }, .{ .width = 20, .height = 0 });
    const base2 = try intrinsic.createNode(.{
        .width = .{ .flex = 1 },
        .height = .{ .fixed = 10 },
    }, .{ .width = 20, .height = 0 });
    try intrinsic.appendChild(iroot, base1);
    try intrinsic.appendChild(iroot, base2);

    // Total outer base = (20 + 10 margin) + 20 = 50; free = 150.
    // Both items have equal weight and base 20, so each grows by 75 => 95.
    _ = intrinsic.layout(.{ .width = 200, .height = 50 });
    try expectApprox(intrinsic.rect(base1).width, 95);
    try expectApprox(intrinsic.rect(base2).width, 95);
    try expectApprox(intrinsic.rect(base1).x, 5);
    try expectApprox(intrinsic.rect(base2).x, 105);

    var shrink = try Layout.init(testing.allocator, .{ .direction = .row });
    defer shrink.deinit();
    const sroot = shrink.root();
    const fixed = try shrink.createNode(.{ .width = .{ .fixed = 60 }, .height = .{ .fixed = 10 } }, .{});
    const s1 = try shrink.createNode(.{ .width = .{ .flex = 1 }, .height = .{ .fixed = 10 } }, .{ .width = 40, .height = 0 });
    const s2 = try shrink.createNode(.{ .width = .{ .flex = 1 }, .height = .{ .fixed = 10 } }, .{ .width = 40, .height = 0 });
    try shrink.appendChild(sroot, fixed);
    try shrink.appendChild(sroot, s1);
    try shrink.appendChild(sroot, s2);

    // Base total = 60 + 40 + 40 = 140, free = -40, shrink pool = 80,
    // fraction = 0.5 => flexible widths become 20 each.
    _ = shrink.layout(.{ .width = 100, .height = 50 });
    try expectApprox(shrink.rect(fixed).width, 60);
    try expectApprox(shrink.rect(s1).width, 20);
    try expectApprox(shrink.rect(s2).width, 20);
    try expectApprox(shrink.rect(s2).x, 80);
}

test "column flex consumes free height and respects auto-sized cross axis" {
    var layout = try Layout.init(testing.allocator, .{ .direction = .column });
    defer layout.deinit();
    const root = layout.root();

    const header = try layout.createNode(.{
        .width = .{ .percent = 100 },
        .height = .{ .fixed = 40 },
    }, .{});
    const body = try layout.createNode(.{
        .width = .{ .percent = 100 },
        .height = .{ .flex = 1 },
    }, .{ .width = 0, .height = 20 });
    try layout.appendChild(root, header);
    try layout.appendChild(root, body);

    _ = layout.layout(.{ .width = 100, .height = 200 });
    try expectRectApprox(layout.rect(header), .{ .x = 0, .y = 0, .width = 100, .height = 40 });
    try expectRectApprox(layout.rect(body), .{ .x = 0, .y = 40, .width = 100, .height = 160 });
}

test "fixed, percent, leaf intrinsic and empty container sizing" {
    var layout = try Layout.init(testing.allocator, .{
        .direction = .column,
        .padding = Edges.all(10),
    });
    defer layout.deinit();
    const root = layout.root();

    const leaf = try layout.createNode(.{
        .width = .{ .fixed = 50 },
        .height = .{ .fixed = 20 },
        .padding = Edges.all(2),
    }, .{ .width = 999, .height = 999 });
    const percent_child = try layout.createNode(.{
        .width = .{ .percent = 50 },
        .height = .{ .percent = 25 },
    }, .{});
    const auto_leaf = try layout.createNode(.{
        .padding = Edges.all(2),
    }, .{ .width = 30, .height = 12 });
    const empty = try layout.createNode(.{
        .padding = Edges.all(3),
    }, .{});
    try layout.appendChild(root, leaf);
    try layout.appendChild(root, percent_child);
    try layout.appendChild(root, auto_leaf);
    try layout.appendChild(root, empty);

    _ = layout.layout(.{ .width = 200, .height = 100 });
    try expectRectApprox(layout.contentRect(root), .{ .x = 10, .y = 10, .width = 180, .height = 80 });
    try expectRectApprox(layout.rect(leaf), .{ .x = 10, .y = 10, .width = 50, .height = 20 });
    try expectRectApprox(layout.contentRect(leaf), .{ .x = 12, .y = 12, .width = 46, .height = 16 });
    try expectRectApprox(layout.rect(percent_child), .{ .x = 10, .y = 30, .width = 90, .height = 20 });
    try expectRectApprox(layout.rect(auto_leaf), .{ .x = 10, .y = 50, .width = 34, .height = 16 });
    try expectRectApprox(layout.rect(empty), .{ .x = 10, .y = 66, .width = 6, .height = 6 });
}

test "root resize updates constraints and reports geometry changes" {
    var layout = try Layout.init(testing.allocator, .{ .direction = .column });
    defer layout.deinit();
    const root = layout.root();
    const child = try layout.createNode(.{
        .width = .{ .percent = 50 },
        .height = .{ .flex = 1 },
    }, .{});
    try layout.appendChild(root, child);

    const first = layout.layout(.{ .width = 100, .height = 100 });
    try testing.expect(first.changed);
    try expectRectApprox(layout.rect(child), .{ .x = 0, .y = 0, .width = 50, .height = 100 });

    const same = layout.layout(.{ .width = 100, .height = 100 });
    try testing.expect(!same.changed);
    try testing.expectEqual(@as(usize, 0), same.resolved_nodes);
    try testing.expectEqual(@as(usize, 0), same.arranged_nodes);
    try testing.expect(!layout.changed());

    const resized = layout.layout(.{ .width = 200, .height = 150 });
    try testing.expect(resized.changed);
    try expectRectApprox(layout.rect(root), .{ .x = 0, .y = 0, .width = 200, .height = 150 });
    try expectRectApprox(layout.rect(child), .{ .x = 0, .y = 0, .width = 100, .height = 150 });

    const shrunk = layout.layout(.{ .width = 100, .height = 50 });
    try testing.expect(shrunk.changed);
    try expectRectApprox(layout.rect(child), .{ .x = 0, .y = 0, .width = 50, .height = 50 });
}

test "zero-size, empty, negative and non-finite inputs are handled defensively" {
    var layout = try Layout.init(testing.allocator, .{
        .direction = .row,
        .padding = Edges.all(-5),
        .gap = -10,
    });
    defer layout.deinit();
    const root = layout.root();

    const zero = try layout.createNode(.{
        .width = .{ .fixed = 0 },
        .height = .{ .fixed = 0 },
        .margin = Edges.all(-2),
    }, .{});
    const negative = try layout.createNode(.{
        .width = .{ .fixed = -20 },
        .height = .{ .fixed = -30 },
        .margin = Edges.all(-4),
    }, .{ .width = -1, .height = -1 });
    const positive = try layout.createNode(.{
        .width = .{ .fixed = 20 },
        .height = .{ .fixed = 10 },
    }, .{});
    try layout.appendChild(root, zero);
    try layout.appendChild(root, negative);
    try layout.appendChild(root, positive);

    _ = layout.layout(.{ .width = 100, .height = 100 });
    try expectRectApprox(layout.contentRect(root), .{ .x = 0, .y = 0, .width = 100, .height = 100 });
    try expectRectApprox(layout.rect(zero), .{ .x = 0, .y = 0, .width = 0, .height = 0 });
    try expectRectApprox(layout.rect(negative), .{ .x = 0, .y = 0, .width = 0, .height = 0 });
    try expectRectApprox(layout.rect(positive), .{ .x = 0, .y = 0, .width = 20, .height = 10 });

    // Negative and non-finite root sizes clamp to an empty root instead of
    // propagating NaN or negative extents.
    _ = layout.layout(.{ .width = -50, .height = std.math.nan(f32) });
    try expectRectApprox(layout.rect(root), .{ .x = 0, .y = 0, .width = 0, .height = 0 });
    try testing.expect(layout.clipRect(root).isEmpty());
    try testing.expect(layout.clipRect(positive).isEmpty());
    try testing.expect(std.math.isFinite(layout.rect(positive).x));
    try testing.expect(std.math.isFinite(layout.rect(positive).y));

    // Padding larger than the box collapses the content rect to zero size.
    var collapsed = try Layout.init(testing.allocator, .{ .padding = Edges.all(10) });
    defer collapsed.deinit();
    _ = collapsed.layout(.{ .width = 5, .height = 5 });
    try expectRectApprox(collapsed.contentRect(collapsed.root()), .{ .x = 10, .y = 10, .width = 0, .height = 0 });
}

test "clipping intersects own rect with ancestors and content clips descendants" {
    var layout = try Layout.init(testing.allocator, .{});
    defer layout.deinit();
    const root = layout.root();

    const container = try layout.createNode(.{
        .direction = .row,
        .width = .{ .fixed = 80 },
        .height = .{ .fixed = 50 },
        .margin = .{ .left = 40, .top = 20 },
        .padding = Edges.all(5),
        .clip = true,
    }, .{});
    const child = try layout.createNode(.{
        .width = .{ .fixed = 200 },
        .height = .{ .fixed = 200 },
    }, .{});
    try layout.appendChild(root, container);
    try layout.appendChild(container, child);

    _ = layout.layout(.{ .width = 100, .height = 100 });
    try expectRectApprox(layout.rect(container), .{ .x = 40, .y = 20, .width = 80, .height = 50 });
    try expectRectApprox(layout.contentRect(container), .{ .x = 45, .y = 25, .width = 70, .height = 40 });
    // The container itself is clipped by the root viewport.
    try expectRectApprox(layout.clipRect(container), .{ .x = 40, .y = 20, .width = 60, .height = 50 });
    // The child is clipped to root viewport and the container content box.
    try expectRectApprox(layout.rect(child), .{ .x = 45, .y = 25, .width = 200, .height = 200 });
    try expectRectApprox(layout.clipRect(child), .{ .x = 45, .y = 25, .width = 55, .height = 40 });

    var style = layout.node(container).style;
    style.clip = false;
    layout.setStyle(container, style);
    const result = layout.layout(.{ .width = 100, .height = 100 });
    try testing.expect(result.changed);
    // Without container clipping the child is limited only by the root.
    try expectRectApprox(layout.clipRect(child), .{ .x = 45, .y = 25, .width = 55, .height = 75 });
}

test "deep nesting accumulates padding and geometry without recursion issues" {
    const depth: usize = 300;
    var layout = try Layout.init(testing.allocator, .{ .direction = .column, .padding = Edges.all(1) });
    defer layout.deinit();
    var parent = layout.root();
    var level: usize = 0;
    while (level < depth) : (level += 1) {
        const direction: Direction = if (level % 2 == 0) .row else .column;
        const node = try layout.createNode(.{
            .direction = direction,
            .padding = Edges.all(1),
        }, .{});
        try layout.appendChild(parent, node);
        parent = node;
    }
    const leaf = try layout.createNode(.{ .padding = Edges.all(1) }, .{ .width = 2, .height = 3 });
    try layout.appendChild(parent, leaf);

    const first = layout.layout(.{ .width = 10000, .height = 10000 });
    try testing.expect(first.changed);
    // Leaf border box is content 2x3 plus padding 1 on every side => 4x5.
    try expectRectApprox(layout.rect(leaf), .{
        .x = @floatFromInt(depth + 1),
        .y = @floatFromInt(depth + 1),
        .width = 4,
        .height = 5,
    });
    // The direct child of root wraps the leaf in `depth` auto containers.
    const root_child = layout.node(layout.root()).first_child.?;
    try expectApprox(layout.rect(root_child).width, 4 + 2 * @as(f32, @floatFromInt(depth)));
    try expectApprox(layout.rect(root_child).height, 5 + 2 * @as(f32, @floatFromInt(depth)));

    const second = layout.layout(.{ .width = 10000, .height = 10000 });
    try testing.expect(!second.changed);
    try testing.expectEqual(@as(usize, 0), second.resolved_nodes);
    try testing.expectEqual(@as(usize, 0), second.arranged_nodes);
}

test "cache invalidation skips clean siblings and reports unchanged geometry" {
    var layout = try Layout.init(testing.allocator, .{ .direction = .row });
    defer layout.deinit();
    const root = layout.root();
    const a = try layout.createNode(.{ .width = .{ .fixed = 50 }, .height = .{ .fixed = 20 } }, .{});
    const b = try layout.createNode(.{ .width = .{ .fixed = 50 }, .height = .{ .fixed = 20 } }, .{});
    const c = try layout.createNode(.{ .width = .{ .fixed = 50 }, .height = .{ .fixed = 20 } }, .{});
    try layout.appendChild(root, a);
    try layout.appendChild(root, b);
    try layout.appendChild(root, c);

    const first = layout.layout(.{ .width = 200, .height = 100 });
    try testing.expect(first.changed);
    try expectRectApprox(layout.rect(b), .{ .x = 50, .y = 0, .width = 50, .height = 20 });
    try expectRectApprox(layout.rect(c), .{ .x = 100, .y = 0, .width = 50, .height = 20 });

    const hit = layout.layout(.{ .width = 200, .height = 100 });
    try testing.expect(!hit.changed);
    try testing.expectEqual(@as(usize, 0), hit.resolved_nodes);
    try testing.expectEqual(@as(usize, 0), hit.arranged_nodes);

    // Only root and the modified child are resolved; the clean siblings reuse
    // their resolve caches. Arrangement must still visit the siblings because
    // their positions shift, but their subtrees contain no extra nodes.
    layout.setStyle(a, .{ .width = .{ .fixed = 60 }, .height = .{ .fixed = 20 } });
    const changed = layout.layout(.{ .width = 200, .height = 100 });
    try testing.expect(changed.changed);
    try testing.expectEqual(@as(usize, 2), changed.resolved_nodes);
    try testing.expectEqual(@as(usize, 4), changed.arranged_nodes);
    try expectRectApprox(layout.rect(a), .{ .x = 0, .y = 0, .width = 60, .height = 20 });
    try expectRectApprox(layout.rect(b), .{ .x = 60, .y = 0, .width = 50, .height = 20 });
    try expectRectApprox(layout.rect(c), .{ .x = 110, .y = 0, .width = 50, .height = 20 });

    // Changing a fixed leaf's content size invalidates caches but leaves all
    // committed geometry unchanged; the result reports no layout change.
    layout.setContentSize(a, .{ .width = 500, .height = 500 });
    const unchanged = layout.layout(.{ .width = 200, .height = 100 });
    try testing.expect(!unchanged.changed);
    try testing.expectEqual(@as(usize, 2), unchanged.resolved_nodes);
    try testing.expectEqual(@as(usize, 2), unchanged.arranged_nodes);
    try expectRectApprox(layout.rect(a), .{ .x = 0, .y = 0, .width = 60, .height = 20 });

    const settled = layout.layout(.{ .width = 200, .height = 100 });
    try testing.expect(!settled.changed);
    try testing.expectEqual(@as(usize, 0), settled.resolved_nodes);
    try testing.expectEqual(@as(usize, 0), settled.arranged_nodes);
}

test "steady-state layout performs no allocations" {
    var debug_allocator: std.heap.DebugAllocator(.{ .enable_memory_limit = true }) = .init;
    defer _ = debug_allocator.deinit();
    const gpa = debug_allocator.allocator();

    var layout = try Layout.init(gpa, .{ .direction = .row, .gap = 4 });
    defer layout.deinit();
    const root = layout.root();
    var ids: [8]NodeId = undefined;
    for (&ids, 0..) |*id, index| {
        _ = index;
        id.* = try layout.createNode(.{
            .width = .{ .flex = 1 },
            .height = .{ .fixed = 10 },
        }, .{ .width = 10, .height = 0 });
        try layout.appendChild(root, id.*);
    }

    _ = layout.layout(.{ .width = 400, .height = 100 });
    const baseline = debug_allocator.total_requested_bytes;

    const hit = layout.layout(.{ .width = 400, .height = 100 });
    try testing.expect(!hit.changed);
    try testing.expectEqual(baseline, debug_allocator.total_requested_bytes);

    _ = layout.layout(.{ .width = 500, .height = 120 });
    try testing.expectEqual(baseline, debug_allocator.total_requested_bytes);

    layout.setStyle(ids[3], .{
        .width = .{ .fixed = 30 },
        .height = .{ .fixed = 10 },
    });
    _ = layout.layout(.{ .width = 500, .height = 120 });
    try testing.expectEqual(baseline, debug_allocator.total_requested_bytes);
}

test "fixed-capacity storage reports LayoutFull without allocating" {
    var storage: [3]Node = undefined;
    var layout = try Layout.initFixed(&storage, .{});
    defer layout.deinit();
    try testing.expectEqual(NodeId{ .index = 0 }, layout.root());
    _ = try layout.createNode(.{}, .{});
    _ = try layout.createNode(.{}, .{});
    try testing.expectError(error.LayoutFull, layout.createNode(.{}, .{}));
    // The tree left in the full layout is still usable and lays out.
    const root = layout.root();
    try layout.appendChild(root, .{ .index = 1 });
    const result = layout.layout(.{ .width = 10, .height = 10 });
    try testing.expect(result.changed);
    try expectRectApprox(layout.rect(.{ .index = 1 }), .{ .x = 0, .y = 0, .width = 0, .height = 0 });

    var empty_storage: [0]Node = .{};
    try testing.expectError(error.LayoutFull, Layout.initFixed(&empty_storage, .{}));
}

test "detach unlinks a subtree, preserves siblings and invalidates layout" {
    var layout = try Layout.init(testing.allocator, .{ .direction = .row, .gap = 4 });
    defer layout.deinit();
    const root = layout.root();
    const a = try layout.createNode(.{ .width = .{ .fixed = 10 }, .height = .{ .fixed = 10 } }, .{});
    const b = try layout.createNode(.{ .width = .{ .fixed = 20 }, .height = .{ .fixed = 10 } }, .{});
    const c = try layout.createNode(.{ .width = .{ .fixed = 30 }, .height = .{ .fixed = 10 } }, .{});
    const leaf = try layout.createNode(.{ .width = .{ .fixed = 5 }, .height = .{ .fixed = 5 } }, .{});
    try layout.appendChild(root, a);
    try layout.appendChild(root, b);
    try layout.appendChild(root, c);
    try layout.appendChild(b, leaf);
    _ = layout.layout(.{ .width = 200, .height = 100 });
    try expectRectApprox(layout.rect(b), .{ .x = 14, .y = 0, .width = 20, .height = 10 });
    try expectRectApprox(layout.rect(c), .{ .x = 38, .y = 0, .width = 30, .height = 10 });
    try expectRectApprox(layout.rect(leaf), .{ .x = 14, .y = 0, .width = 5, .height = 5 });

    try layout.detach(b);
    try testing.expect(layout.node(b).parent == null);
    try testing.expect(layout.node(b).next_sibling == null);
    try testing.expect((layout.node(b).first_child.?.eql(leaf)));
    try testing.expect((layout.node(root).first_child.?.eql(a)));
    try testing.expect((layout.node(a).next_sibling.?.eql(c)));
    try testing.expect((layout.node(root).last_child.?.eql(c)));
    const result = layout.layout(.{ .width = 200, .height = 100 });
    try testing.expect(result.changed);
    try expectRectApprox(layout.rect(c), .{ .x = 14, .y = 0, .width = 30, .height = 10 });

    // Detaching the first and last child repairs both ends of the chain.
    try layout.detach(a);
    try testing.expect(layout.node(root).first_child.?.eql(c));
    try testing.expect(layout.node(root).last_child.?.eql(c));
    try layout.detach(c);
    try testing.expect(layout.node(root).first_child == null);
    try testing.expect(layout.node(root).last_child == null);
    try layout.detach(c);
    try testing.expectError(error.InvalidNode, layout.detach(.{ .index = 99 }));

    // A detached subtree can be appended again and participates in layout.
    try layout.appendChild(root, b);
    const reattached = layout.layout(.{ .width = 200, .height = 100 });
    try testing.expect(reattached.changed);
    try expectRectApprox(layout.rect(b), .{ .x = 0, .y = 0, .width = 20, .height = 10 });
}

test "appendChild validates nodes, duplicates and cycles" {
    var layout = try Layout.init(testing.allocator, .{});
    defer layout.deinit();
    const root = layout.root();
    const a = try layout.createNode(.{}, .{});
    const b = try layout.createNode(.{}, .{});
    try layout.appendChild(root, a);
    try layout.appendChild(a, b);

    try testing.expectError(error.InvalidNode, layout.appendChild(.{ .index = 99 }, a));
    try testing.expectError(error.InvalidNode, layout.appendChild(root, .{ .index = 99 }));
    try testing.expectError(error.SelfParent, layout.appendChild(a, a));
    try testing.expectError(error.AlreadyHasParent, layout.appendChild(root, a));
    try testing.expectError(error.Cycle, layout.appendChild(b, root));

    // Failed edits left the structure unchanged and layout still works.
    _ = layout.layout(.{ .width = 20, .height = 20 });
    try expectRectApprox(layout.rect(a), .{ .x = 0, .y = 0, .width = 0, .height = 0 });
    try expectRectApprox(layout.rect(b), .{ .x = 0, .y = 0, .width = 0, .height = 0 });
}
