//! The session's unprivileged hardware inventory and benchmark helper.
const std = @import("std");
const Context = @import("context.zig").Context;

pub fn add(ctx: Context, test_step: *std.Build.Step) *std.Build.Step {
    const b = ctx.b;
    const module = b.createModule(.{
        .root_source_file = b.path("src/system_info_main.zig"),
        .target = ctx.target,
        .optimize = ctx.optimize,
        .link_libc = true,
    });
    module.addImport("platform", ctx.platform_mod);
    module.addImport("config", ctx.config_mod);
    module.addImport("c", ctx.c.libc);
    module.addCSourceFile(.{ .file = b.path("src/system_info/gpu.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    module.linkSystemLibrary("egl", .{});
    module.linkSystemLibrary("glesv2", .{});
    const helper = b.addExecutable(.{ .name = "rediwm-system-info", .root_module = module, .use_llvm = ctx.use_llvm, .use_lld = ctx.use_llvm });
    const install = b.addInstallArtifact(helper, .{});
    b.getInstallStep().dependOn(&install.step);
    b.step("system-info", "Build and install the System Information helper").dependOn(&install.step);
    const tests = b.addRunArtifact(b.addTest(.{ .root_module = module }));
    b.step("test-system-info", "Test System Information collection and reporting").dependOn(&tests.step);
    test_step.dependOn(&tests.step);
    return &install.step;
}
