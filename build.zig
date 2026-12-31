const std = @import("std");

pub fn build(b: *std.Build) void {
    const reactive = b.option(bool, "reactive", "Enable reactive bindings") orelse false;
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const ziv = b.addModule("ziv", .{
        .root_source_file = b.path(if (reactive) "src/ziv_reactive.zig" else "src/ziv.zig"),
        .target = target,
        .optimize = optimize,
    });
    const tests = b.addRunArtifact(b.addTest(.{ .root_module = ziv }));
    b.step("test", "Run Ziv tests").dependOn(&tests.step);

    if (target.result.os.tag != .macos) {
        const unavailable = b.addFail("run-macos, test-macos and the ziv-macos example require a macOS target");
        b.step("run-macos", "Unavailable: native macOS example requires a macOS target")
            .dependOn(&unavailable.step);
        b.step("test-macos", "Unavailable: macOS adapter tests require a macOS target")
            .dependOn(&unavailable.step);
        return;
    }

    const macos_example = b.createModule(.{
        .root_source_file = b.path("macos_root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    macos_example.addIncludePath(b.path("src"));
    macos_example.addCSourceFile(.{
        .file = b.path("src/platform/macos/window.m"),
        .flags = &.{"-fobjc-arc"},
    });
    macos_example.addCSourceFile(.{
        .file = b.path("src/platform/macos/coretext.m"),
        .flags = &.{"-fobjc-arc"},
    });
    macos_example.linkFramework("Cocoa", .{});
    macos_example.linkFramework("CoreGraphics", .{});
    macos_example.linkFramework("CoreText", .{});
    macos_example.linkFramework("Foundation", .{});

    const macos_exe = b.addExecutable(.{
        .name = "ziv-macos",
        .root_module = macos_example,
    });
    b.installArtifact(macos_exe);

    const run_macos = b.addRunArtifact(macos_exe);
    run_macos.step.dependOn(b.getInstallStep());
    b.step("run-macos", "Build and run the native macOS example window")
        .dependOn(&run_macos.step);

    const macos_adapter = b.createModule(.{
        .root_source_file = b.path("macos_root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    macos_adapter.addIncludePath(b.path("src"));
    macos_adapter.addCSourceFile(.{
        .file = b.path("src/platform/macos/window.m"),
        .flags = &.{"-fobjc-arc"},
    });
    macos_adapter.addCSourceFile(.{
        .file = b.path("src/platform/macos/coretext.m"),
        .flags = &.{"-fobjc-arc"},
    });
    macos_adapter.linkFramework("Cocoa", .{});
    macos_adapter.linkFramework("CoreGraphics", .{});
    macos_adapter.linkFramework("CoreText", .{});
    macos_adapter.linkFramework("Foundation", .{});
    const macos_tests = b.addRunArtifact(b.addTest(.{ .root_module = macos_adapter }));
    b.step("test-macos", "Run macOS adapter tests").dependOn(&macos_tests.step);
}
