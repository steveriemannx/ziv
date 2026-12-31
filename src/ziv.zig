pub const core = @import("core.zig");
pub const geometry = @import("geometry.zig");
pub const layout = @import("layout.zig");
pub const paint = @import("paint.zig");
pub const software = @import("software.zig");
pub const bitmap_font = @import("bitmap_font.zig");
pub const font = @import("font.zig");
pub const input = @import("input.zig");
pub const text = @import("text.zig");
pub const runtime = @import("runtime.zig");
pub const controls = @import("controls.zig");
pub const app = @import("app.zig");

pub const Node = core.Node;
pub const NodeId = core.NodeId;
pub const Scene = core.Scene;

test {
    _ = core;
    _ = geometry;
    _ = layout;
    _ = paint;
    _ = software;
    _ = bitmap_font;
    _ = font;
    _ = input;
    _ = text;
    _ = runtime;
    _ = app;
    _ = controls;
}

test "headless modules compose without a reactive runtime" {
    const testing = @import("std").testing;

    var scene_slots: core.Scene.FixedStorage(2) = .{};
    var scene: core.Scene = undefined;
    try scene.initFixed(scene_slots.slots[0..]);
    defer scene.deinit();
    const root_id = try scene.create();
    const child_id = try scene.create();
    try scene.appendChild(root_id, child_id);

    var layout_nodes: [2]layout.Node = undefined;
    var boxes = try layout.Layout.initFixed(&layout_nodes, .{ .direction = .row });
    defer boxes.deinit();
    const child_box = try boxes.createNode(.{
        .width = .{ .fixed = 4 },
        .height = .{ .fixed = 4 },
    }, .{});
    try boxes.appendChild(boxes.root(), child_box);
    const result = boxes.layout(.{ .width = 8, .height = 8 });
    try testing.expect(result.changed);

    const targets = [_]input.HitTarget{
        .{ .id = root_id, .bounds = boxes.rect(boxes.root()) },
        .{ .id = child_id, .bounds = boxes.rect(child_box) },
    };
    const validator = input.Validator.fromScene(&scene);
    const hit = input.hitTest(&targets, .{ .x = 2, .y = 2 }, validator).?;
    try testing.expect(hit.eql(child_id));

    var mono: text.Monospace = .{ .advance_width = 4 };
    var clusters: [16]text.Cluster = undefined;
    var lines: [4]text.Line = undefined;
    const text_view = try text.layout(
        "hi 你好",
        mono.metrics(),
        .{ .max_width = 100 },
        .{ .clusters = clusters[0..], .lines = lines[0..] },
    );
    try testing.expectEqual(@as(usize, 1), text_view.lines.len);
    try testing.expectEqualStrings("hi 你好", text_view.lineText(text_view.lines[0]));

    var command_storage: [5]paint.Command = undefined;
    var commands = paint.CommandList.initFixed(command_storage[0..]);
    try commands.clear(paint.Color.black);
    try commands.pushClip(boxes.rect(child_box));
    try commands.fillRect(boxes.rect(child_box), paint.Color.rgb(255, 0, 0));
    try commands.popClip();

    var pixels: [8 * 8 * 4]u8 = undefined;
    const surface = try software.Surface.init(pixels[0..], 8, 8, 8 * 4);
    var clip_storage: [1]paint.Clip = undefined;
    var renderer = software.Renderer.init(surface, clip_storage[0..]);
    try renderer.render(commands.slice());
    const inside = surface.getPixel(0, 0);
    const outside = surface.getPixel(4, 0);
    try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, inside);
    try testing.expectEqual([4]u8{ 0, 0, 0, 255 }, outside);
}
