const Node = @import("core.zig").Node;
const Visibility = @import("reactive.zig").Signal(bool);

pub const VisibilityBinding = struct {
    /// Keep the node and signal at stable addresses until detach.
    pub fn attach(signal: *Visibility, node: *Node) !Visibility.Subscription {
        return signal.subscribe(.{ .context = node, .notify = update });
    }

    fn update(context: *anyopaque, visible: bool) void {
        const node: *Node = @ptrCast(@alignCast(context));
        node.setVisible(visible);
    }
};

test "attach synchronizes, rejects replacement and stops updates on detach" {
    const testing = @import("std").testing;
    var signal: Visibility = .{ .value = false };
    var node: Node = .{};
    var other: Node = .{};
    const binding = try VisibilityBinding.attach(&signal, &node);
    try testing.expect(!node.visible);
    try testing.expectError(error.AlreadyBound, VisibilityBinding.attach(&signal, &other));
    _ = node.takePaintRequest();
    signal.set(true);
    try testing.expect(node.visible and node.takePaintRequest());
    binding.detach();
    signal.set(false);
    try testing.expect(node.visible and !node.takePaintRequest());
    const replacement = try VisibilityBinding.attach(&signal, &other);
    defer replacement.detach();
    binding.detach();
    try testing.expect(!other.visible);
    signal.set(true);
    try testing.expect(other.visible);
}
