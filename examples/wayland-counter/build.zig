const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const rediwm = b.dependency("rediwm", .{ .target = target, .optimize = optimize, .@"client-only" = true });
    const app = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "app_kit", .module = rediwm.module("app_kit") }},
    });
    const exe = b.addExecutable(.{ .name = "toolkit-counter", .root_module = app });
    b.installArtifact(exe);
    b.step("test", "Test counter input through the app kit")
        .dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = app })).step);
}
