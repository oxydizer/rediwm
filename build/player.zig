//! rediwm-player: the background audio player (src/player/, plain C with GIO).
//! miniaudio lives in its own library so the player's code keeps -Werror and
//! UBSan while the vendored implementation is built as shipped.

const std = @import("std");
const Context = @import("context.zig").Context;
const localizedData = @import("support.zig").localizedData;

pub fn miniaudio(ctx: Context) *std.Build.Step.Compile {
    const b = ctx.b;
    const lib = b.addLibrary(.{
        .name = "miniaudio",
        .linkage = .static,
        .root_module = b.createModule(.{ .target = ctx.target, .optimize = ctx.optimize, .link_libc = true, .sanitize_c = .off }),
    });
    lib.root_module.addCSourceFile(.{ .file = b.path("src/player/miniaudio_impl.c"), .flags = &.{ "-std=c11", "-w" } });

    return lib;
}

/// The player's executable. `test_null_device` builds the noninstalled test
/// fixture, whose output is miniaudio's paced null device.
pub fn executable(ctx: Context, name: []const u8, test_null_device: bool) *std.Build.Step.Compile {
    const b = ctx.b;
    const player = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{ .target = ctx.target, .optimize = ctx.optimize, .link_libc = true }),
    });
    inline for (.{ "main.c", "engine.c", "queue.c", "mpris.c" }) |part| {
        player.root_module.addCSourceFile(.{
            .file = b.path("src/player/" ++ part),
            .flags = if (test_null_device) &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-DRP_TEST_NULL_DEVICE" } else &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
        });
    }
    player.root_module.linkLibrary(miniaudio(ctx));
    player.root_module.linkSystemLibrary("gio-2.0", .{});
    player.root_module.linkSystemLibrary("gobject-2.0", .{});
    player.root_module.linkSystemLibrary("glib-2.0", .{});
    player.root_module.linkSystemLibrary("m", .{});
    return player;
}

pub fn add(ctx: Context) void {
    const b = ctx.b;
    const player = executable(ctx, "rediwm-player", false);
    // Noninstalled synthetic provider. The harness uses a private bus and
    // independent busctl/dbus-monitor clients; no audio device or file I/O.
    const fixture = b.addExecutable(.{
        .name = "rediwm-player-native-mpris-fixture",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/player_native_mpris_fixture_main.zig"), .target = ctx.target, .optimize = ctx.optimize, .link_libc = true }),
    });
    fixture.root_module.addImport("dbus", ctx.dbus_mod);
    fixture.root_module.addImport("wayland", ctx.wayland);
    fixture.root_module.addImport("platform", ctx.platform_mod);
    fixture.root_module.linkSystemLibrary("wayland-server", .{});
    const run_native = b.addSystemCommand(&.{ "dbus-run-session", "--", "python3" });
    run_native.addFileArg(b.path("tests/player_native_mpris.py"));
    run_native.addArtifactArg(fixture);
    b.step("test-player-native-mpris", "Qualify the synthetic native MPRIS provider on a private bus").dependOn(&run_native.step);
    const engine_fixture = b.addExecutable(.{
        .name = "rediwm-player-native-engine-fixture",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/player_native_engine_fixture_main.zig"), .target = ctx.target, .optimize = ctx.optimize, .link_libc = true }),
    });
    engine_fixture.root_module.addImport("platform", ctx.platform_mod);
    engine_fixture.root_module.addImport("c_player_engine", @import("support.zig").cHeader(b, ctx.target, ctx.optimize, b.path("src/player/engine.h"), &.{}));
    engine_fixture.root_module.addCSourceFile(.{ .file = b.path("src/player/engine.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-DRP_TEST_NULL_DEVICE" } });
    engine_fixture.root_module.linkLibrary(miniaudio(ctx));
    engine_fixture.root_module.linkSystemLibrary("m", .{});
    const run_engine = b.addSystemCommand(&.{"python3"});
    run_engine.addFileArg(b.path("tests/player_native_engine.py"));
    run_engine.addArtifactArg(engine_fixture);
    b.step("test-player-native-engine", "Qualify the native Zig engine owner with paced null audio").dependOn(&run_engine.step);
    const controller_fixture = b.addExecutable(.{
        .name = "rediwm-player-native-controller-fixture",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/player_native_controller_fixture_main.zig"), .target = ctx.target, .optimize = ctx.optimize, .link_libc = true }),
    });
    controller_fixture.root_module.addImport("dbus", ctx.dbus_mod);
    controller_fixture.root_module.addImport("wayland", ctx.wayland);
    controller_fixture.root_module.addImport("platform", ctx.platform_mod);
    controller_fixture.root_module.addImport("c_player_engine", @import("support.zig").cHeader(b, ctx.target, ctx.optimize, b.path("src/player/engine.h"), &.{}));
    controller_fixture.root_module.addCSourceFile(.{ .file = b.path("src/player/engine.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-DRP_TEST_NULL_DEVICE" } });
    controller_fixture.root_module.linkLibrary(miniaudio(ctx));
    controller_fixture.root_module.linkSystemLibrary("m", .{});
    const run_controller = b.addSystemCommand(&.{"python3"});
    run_controller.addFileArg(b.path("tests/player_native_engine.py"));
    run_controller.addArtifactArg(controller_fixture);
    b.step("test-player-native-controller", "Qualify native playback command handling with paced null audio").dependOn(&run_controller.step);
    // Actual native runtime, still noninstalled. Use the existing private-bus
    // MPRIS suite against paced-null audio before changing the installed player.
    const runtime_fixture = b.addExecutable(.{
        .name = "rediwm-player-native-runtime-fixture",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/player_native_main.zig"), .target = ctx.target, .optimize = ctx.optimize, .link_libc = true }),
    });
    runtime_fixture.root_module.addImport("dbus", ctx.dbus_mod);
    runtime_fixture.root_module.addImport("wayland", ctx.wayland);
    runtime_fixture.root_module.addImport("platform", ctx.platform_mod);
    runtime_fixture.root_module.addImport("c_player_engine", @import("support.zig").cHeader(b, ctx.target, ctx.optimize, b.path("src/player/engine.h"), &.{}));
    runtime_fixture.root_module.addCSourceFile(.{ .file = b.path("src/player/engine.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-DRP_TEST_NULL_DEVICE" } });
    runtime_fixture.root_module.linkLibrary(miniaudio(ctx));
    runtime_fixture.root_module.linkSystemLibrary("wayland-server", .{});
    runtime_fixture.root_module.linkSystemLibrary("m", .{});
    const run_runtime = b.addSystemCommand(&.{"python3"});
    run_runtime.addFileArg(b.path("tests/player_mpris.py"));
    run_runtime.addArtifactArg(runtime_fixture);
    run_runtime.addArg("--native-runtime");
    b.step("test-player-native-runtime", "Qualify the integrated Zig player with private MPRIS and paced null audio").dependOn(&run_runtime.step);
    const install = b.addInstallArtifact(player, .{});
    // Registers the player for audio types, so Open With lists it and an
    // explicit default can replace it (Files falls back to it otherwise).
    const entry = b.addInstallFileWithDir(localizedData(b, ctx.i18n_tool, ctx.layout.prefix, "data/rediwm-player.desktop"), .prefix, "share/applications/rediwm-player.desktop");
    const license = b.addInstallFileWithDir(b.path("third_party/miniaudio/LICENSE"), .prefix, "share/licenses/rediwm/miniaudio-LICENSE");
    b.getInstallStep().dependOn(&install.step);
    b.getInstallStep().dependOn(&entry.step);
    b.getInstallStep().dependOn(&license.step);
    const step = b.step("player", "Build the background audio player");
    step.dependOn(&install.step);
    step.dependOn(&entry.step);
    step.dependOn(&license.step);
}
