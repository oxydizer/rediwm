const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const toolkit = b.addModule("widget_toolkit", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const unit_tests = b.addTest(.{ .root_module = toolkit });
    b.step("test", "Run toolkit unit tests").dependOn(&b.addRunArtifact(unit_tests).step);

    const preview = b.addExecutable(.{
        .name = "footer-preview",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/footer_preview.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "widget_toolkit", .module = toolkit }},
        }),
    });
    b.installArtifact(preview);
    b.step("demo", "Write an SVG preview of the dialog footer to stdout")
        .dependOn(&b.addRunArtifact(preview).step);
}
