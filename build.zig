const std = @import("std");

pub fn build(b: *std.Build) void {
    const reactive = b.option(bool, "reactive", "Enable reactive bindings") orelse false;
    const ziv = b.addModule("ziv", .{
        .root_source_file = b.path(if (reactive) "src/ziv_reactive.zig" else "src/ziv.zig"),
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
    });
    const tests = b.addRunArtifact(b.addTest(.{ .root_module = ziv }));
    b.step("test", "Run Ziv tests").dependOn(&tests.step);
}
