//! Shared recorder executable for the default and independent desktops.
const std = @import("std");
const Context = @import("context.zig").Context;

pub fn add(ctx: Context) *std.Build.Step.Compile {
    const b = ctx.b;
    const recorder = b.addExecutable(.{
        .name = "rediwm-recorder",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/recorder_main.zig"), .target = ctx.target, .optimize = ctx.optimize, .link_libc = true }),
        .use_llvm = ctx.use_llvm,
        .use_lld = ctx.use_llvm,
    });
    recorder.root_module.addImport("wayland", ctx.wayland);
    recorder.root_module.addImport("platform", ctx.platform_mod);
    recorder.root_module.addImport("c", ctx.c.libc);
    recorder.root_module.addImport("c_av", ctx.c.av);
    recorder.root_module.addImport("c_gbm", ctx.c.gbm);
    for ([_][]const u8{ "wayland-client", "libavformat", "libavcodec", "libavutil", "libswscale", "gbm", "libva" }) |lib| recorder.root_module.linkSystemLibrary(lib, .{});
    const install_recorder = b.addInstallArtifact(recorder, .{});
    b.getInstallStep().dependOn(&install_recorder.step);
    b.step("recorder", "Build the screen recorder").dependOn(&install_recorder.step);
    return recorder;
}
