//! Unit, integration and C test steps.

const std = @import("std");
const Context = @import("context.zig").Context;
const Session = @import("session.zig").Session;
const support = @import("support.zig");
const addBass = support.addBass;
const addGlass = support.addGlass;
const addThumbCodec = support.addThumbCodec;
const addFilesTerminal = support.addFilesTerminal;
const addVolumes = support.addVolumes;

pub const ZigTests = struct {
    test_step: *std.Build.Step,
    ui_tests_module: *std.Build.Module,
    ipc_tests_module: *std.Build.Module,
    files_tests: *std.Build.Step.Compile,
    images_tests: *std.Build.Step.Compile,
    editor_tests: *std.Build.Step.Compile,
    clock_tests: *std.Build.Step.Compile,
    pdf_tests: *std.Build.Step.Compile,
    session_tests: *std.Build.Step.Compile,
    share_picker_tests: *std.Build.Step.Compile,
    dbus_tests: *std.Build.Step.Compile,
    dbus_service: *std.Build.Step.Compile,
    polkit_service: *std.Build.Step.Compile,
};

/// The unit test binaries and the `test` step, and the integration suites
/// (tests/*.py) with their `test-*` steps.
pub fn addZig(ctx: Context, session: Session, backend: @import("context.zig").CompositorTests, settings_helper: *std.Build.Step.Compile, image_worker: ?*std.Build.Step.Compile) ZigTests {
    const b = ctx.b;
    const target = ctx.target;
    const optimize = ctx.optimize;
    const use_llvm = ctx.use_llvm;
    const i18n_tool = ctx.i18n_tool;
    const wayland = ctx.wayland;
    const xkbcommon = ctx.xkbcommon;
    const pixman = ctx.pixman;
    const wlroots = backend.wlroots;
    const i18n_mod = ctx.i18n_mod;
    const ui_mod = ctx.ui_mod;
    const dbus_mod = ctx.dbus_mod;
    const config_mod = ctx.config_mod;
    const protocol_mod = backend.protocol_mod;
    const session_supervisor = session.session_supervisor;
    const dm_ipc_mod = session.dm_ipc_mod;
    const ws_mod = session.ws_mod;
    const state_write_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/compositor_state_writes.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const run_state_write_tests = b.addRunArtifact(state_write_tests);
    b.step("test-desktop-state-writes", "Test asynchronous desktop state persistence").dependOn(&run_state_write_tests.step);
    const volume_monitor_test = b.addExecutable(.{
        .name = "test-desktop-volume-monitor",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/desktop_volume_monitor.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    volume_monitor_test.root_module.addCSourceFile(.{ .file = b.path("tests/desktop_volume_monitor.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    volume_monitor_test.root_module.addCSourceFile(.{ .file = b.path("tests/volumes_dbus.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    volume_monitor_test.root_module.linkSystemLibrary("gio-2.0", .{});
    addVolumes(b, volume_monitor_test.root_module, ctx.dbus_mod, ctx.wayland, ctx.platform_mod);
    b.step("test-desktop-volume-monitor", "Test storage discovery on a private D-Bus").dependOn(&b.addRunArtifact(volume_monitor_test).step);
    const storage_tests = b.step("test-storage-transport", "Test shared volume transport and private D-Bus lifecycle");
    const transport = b.addTest(.{ .root_module = volume_monitor_test.root_module.import_table.get("volume_bus").? });
    transport.root_module.linkSystemLibrary("wayland-server", .{});
    storage_tests.dependOn(&b.addRunArtifact(transport).step);
    storage_tests.dependOn(&b.addRunArtifact(volume_monitor_test).step);

    // The UI layout engine (src/ui/) isn't wired into the compositor's
    // render loop yet, but its files reach into the rest of src/ (chrome.zig
    // for its SDF primitives, text.zig for glyph metrics, ...), so its test
    // build needs the same system libraries and embedded fonts as the
    // compositor itself.
    const ui_tests_module = b.createModule(.{
        .root_source_file = b.path("src/ui_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    ui_tests_module.addImport("wayland", wayland);
    ui_tests_module.addImport("xkbcommon", xkbcommon);
    ui_tests_module.addImport("wlroots", wlroots);
    ui_tests_module.addImport("pixman", pixman);
    ui_tests_module.addImport("app_kit", ctx.app_kit_mod);
    ui_tests_module.linkSystemLibrary("wayland-server", .{});
    ui_tests_module.linkSystemLibrary("xkbcommon", .{});
    ui_tests_module.linkSystemLibrary("pixman-1", .{});
    ui_tests_module.linkSystemLibrary("freetype2", .{});
    ui_tests_module.linkSystemLibrary("harfbuzz", .{});
    ui_tests_module.linkSystemLibrary("fontconfig", .{});
    ui_tests_module.linkSystemLibrary("cairo", .{});
    ui_tests_module.linkSystemLibrary("libinput", .{});
    ui_tests_module.linkSystemLibrary("libudev", .{});
    ui_tests_module.linkSystemLibrary("png16", .{});
    ui_tests_module.linkSystemLibrary("libarchive", .{});
    support.addWallpaperCodec(b, ui_tests_module);
    addVolumes(b, ui_tests_module, ctx.dbus_mod, ctx.wayland, ctx.platform_mod);
    ui_tests_module.linkSystemLibrary("libpulse", .{});
    inline for (.{ .{ "c_pulse", ctx.c.pulse }, .{ "c_libinput", ctx.c.libinput }, .{ "c_png", ctx.c.png }, .{ "c_archive", ctx.c.archive } }) |entry| ui_tests_module.addImport(entry[0], entry[1]);
    ui_tests_module.linkSystemLibrary("xcb", .{});
    addBass(b, ui_tests_module);
    // Fake PAM is linked only into unit tests; the compositor always uses libpam.
    ui_tests_module.addCSourceFile(.{ .file = b.path("tests/auth_test.c"), .flags = &.{ "-std=c11", "-DREDIWM_AUTH_EMBEDDED_TEST" } });
    ui_tests_module.addCSourceFile(.{ .file = b.path("src/polkit/native.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    support.addVulkan(ui_tests_module, backend.vulkan);
    ui_tests_module.addIncludePath(backend.shader_headers);
    addGlass(b, ui_tests_module, false);
    ui_tests_module.addCSourceFile(.{ .file = b.path("src/gpu_timing.c"), .flags = &.{"-std=c11"} });
    const ui_tests = b.addTest(.{ .root_module = ui_tests_module });
    b.step("build-ui-tests", "Compile shared compositor and Desktop UI tests").dependOn(&ui_tests.step);
    const run_ui_tests = b.addSystemCommand(&.{"env"});
    if (image_worker) |worker| run_ui_tests.addPrefixedArtifactArg("REDIWM_TEST_IMAGE_DECODE=", worker);
    run_ui_tests.addArtifactArg(ui_tests);

    const ipc_tests_module = b.createModule(.{
        .root_source_file = b.path("src/ipc_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    ipc_tests_module.addImport("protocol", protocol_mod);
    ipc_tests_module.linkSystemLibrary("png16", .{});
    ipc_tests_module.addImport("c_png", ctx.c.png);
    const ipc_tests = b.addTest(.{ .root_module = ipc_tests_module });
    const run_ipc_tests = b.addRunArtifact(ipc_tests);

    const test_step = b.step("test", "Run the project unit tests");
    const logs_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/logs_main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    ctx.appImports(logs_tests.root_module);
    logs_tests.root_module.addImport("key_file", ctx.key_file_mod);
    logs_tests.root_module.addImport("c_logs", support.cHeader(b, target, optimize, b.path("src/c/logs.h"), &.{}));
    const run_logs = b.addRunArtifact(logs_tests);
    test_step.dependOn(&run_logs.step);
    b.step("test-logs", "Test RediLogs journal parsing, filtering and export").dependOn(&run_logs.step);
    test_step.dependOn(storage_tests);
    test_step.dependOn(&run_state_write_tests.step);
    const clock_layout_tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/taskbar/clock_layout.zig"), .target = target, .optimize = optimize }) });
    test_step.dependOn(&b.addRunArtifact(clock_layout_tests).step);
    const extended_input_tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/libinput_extended.zig"), .target = target, .optimize = optimize }) });
    const run_extended_input_tests = b.addRunArtifact(extended_input_tests);
    b.step("test-libinput-extended", "Test optional libinput 1.33 device policy on both backends").dependOn(&run_extended_input_tests.step);
    test_step.dependOn(&run_extended_input_tests.step);
    const hover_tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/taskbar/preview_hover.zig"), .target = target, .optimize = optimize }) });
    const run_hover_tests = b.addRunArtifact(hover_tests);
    test_step.dependOn(&run_hover_tests.step);
    b.step("test-taskbar-preview-hover", "Test taskbar preview hover timing").dependOn(&run_hover_tests.step);
    const shader_check = b.addSystemCommand(&.{"python3"});
    shader_check.addFileArg(b.path("tools/scene_shaders.py"));
    shader_check.addArg("verify");
    test_step.dependOn(&shader_check.step);
    const wlroots_tests = b.addTest(.{ .root_module = wlroots });
    const run_wlroots_tests = b.addRunArtifact(wlroots_tests);
    test_step.dependOn(&run_wlroots_tests.step);
    b.step("test-wlroots", "Check every exported wlroots binding against its C headers").dependOn(&run_wlroots_tests.step);
    const i18n_tests = b.addTest(.{ .root_module = i18n_mod });
    const run_i18n_tests = b.addRunArtifact(i18n_tests);
    test_step.dependOn(&run_i18n_tests.step);
    @import("login_tests.zig").add(ctx, test_step);
    const theme_policy_tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/theme_helper/syscall_policy.zig"), .target = target, .optimize = optimize, .link_libc = true }) });
    theme_policy_tests.root_module.addImport("platform", ctx.platform_mod);
    test_step.dependOn(&b.addRunArtifact(theme_policy_tests).step);
    const svg_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/ui/svg.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
    }) });
    support.linkSvg(svg_tests.root_module, ctx.host_svg);
    const run_svg_tests = b.addRunArtifact(svg_tests);
    b.step("test-svg", "Test SVG compatibility and raster output").dependOn(&run_svg_tests.step);
    test_step.dependOn(&run_svg_tests.step);
    // The Plymouth splash generator (build/data.zig) runs on the build host.
    const splash_tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/splash_theme_gen.zig"), .target = b.graph.host, .optimize = optimize, .link_libc = true }) });
    support.linkSvg(splash_tests.root_module, ctx.host_svg);
    splash_tests.root_module.linkSystemLibrary("cairo", .{});
    splash_tests.root_module.addImport("c_gfx", @import("support.zig").cHeader(b, b.graph.host, optimize, b.path("src/c/gfx.h"), &@import("support.zig").gfx_libs));
    test_step.dependOn(&b.addRunArtifact(splash_tests).step);
    const i18n_tool_tests = b.addTest(.{ .root_module = i18n_tool.root_module });
    const run_i18n_tool_tests = b.addSystemCommand(&.{"env"});
    run_i18n_tool_tests.addArtifactArg(i18n_tool_tests);
    test_step.dependOn(&run_i18n_tool_tests.step);
    b.step("test-i18n", "Test locale resolution, catalogs and formatting").dependOn(&run_i18n_tests.step);
    const monitor_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/system_monitor_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    monitor_tests.root_module.addImport("c", ctx.c.libc);
    monitor_tests.root_module.addImport("platform", ctx.platform_mod);
    const run_monitor_tests = b.addRunArtifact(monitor_tests);
    const monitor_test_step = b.step("test-monitor", "Test System Monitor collection, process identity and model");
    monitor_test_step.dependOn(&run_monitor_tests.step);
    test_step.dependOn(&run_monitor_tests.step);
    const printing_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/printing/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    printing_tests.root_module.addImport("c", ctx.c.libc);
    printing_tests.root_module.addImport("dbus", dbus_mod);
    printing_tests.root_module.addImport("i18n", i18n_mod);
    printing_tests.root_module.addImport("platform", ctx.platform_mod);
    printing_tests.root_module.addImport("install_paths", ctx.layout.options);
    printing_tests.root_module.addImport("wayland", wayland);
    printing_tests.root_module.linkSystemLibrary("wayland-server", .{});
    const run_printing_tests = b.addRunArtifact(printing_tests);
    test_step.dependOn(&run_printing_tests.step);
    // NetworkManager parsing that needs no compositor: addresses, profile read/write.
    const network_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/network_tests.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    network_tests.root_module.addImport("dbus", dbus_mod);
    const run_network_tests = b.addRunArtifact(network_tests);
    test_step.dependOn(&run_network_tests.step);
    b.step("test-network", "Test NetworkManager address and profile parsing").dependOn(&run_network_tests.step);
    // Desktop event sounds with private themes and a stand-in player.
    const event_sound_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/event_sounds_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    event_sound_tests.root_module.addImport("wayland", ctx.wayland);
    event_sound_tests.root_module.addImport("platform", ctx.platform_mod);
    event_sound_tests.root_module.addImport("config", config_mod);
    event_sound_tests.root_module.addImport("key_file", ctx.key_file_mod);
    event_sound_tests.root_module.addImport("ui", ui_mod);
    event_sound_tests.root_module.linkSystemLibrary("wayland-server", .{});
    const run_event_sound_tests = b.addRunArtifact(event_sound_tests);
    test_step.dependOn(&run_event_sound_tests.step);
    b.step("test-event-sounds", "Test sound theme lookup, event policy and bounded playback").dependOn(&run_event_sound_tests.step);
    // The Transfers panel's job model, fed endpoint lines without a compositor.
    const transfers_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/transfers/model.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const run_transfers_tests = b.addRunArtifact(transfers_tests);
    test_step.dependOn(&run_transfers_tests.step);
    b.step("test-transfers", "Test the Transfers panel's job model").dependOn(&run_transfers_tests.step);
    // The text diff engine (src/diff), shared by Files and the editor.
    const diff_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/diff/mod.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const run_diff_tests = b.addRunArtifact(diff_tests);
    test_step.dependOn(&run_diff_tests.step);
    b.step("test-diff", "Test the text diff engine").dependOn(&run_diff_tests.step);
    const printers_integration = b.addSystemCommand(&.{"python3"});
    printers_integration.addFileArg(b.path("tests/printers.py"));
    printers_integration.step.dependOn(b.getInstallStep());
    const printers_step = b.step("test-printers", "Test printer diagnostics and private CUPS page lifecycle");
    printers_step.dependOn(&run_printing_tests.step);
    printers_step.dependOn(&printers_integration.step);
    const printers_direct = b.addSystemCommand(&.{"python3"});
    printers_direct.addFileArg(b.path("tests/printers_direct.py"));
    printers_direct.step.dependOn(&printers_integration.step);
    printers_step.dependOn(&printers_direct.step);
    const wallpaper_codec_check = b.addSystemCommand(&.{"python3"});
    wallpaper_codec_check.addFileArg(b.path("tests/wallpaper_codec.py"));
    wallpaper_codec_check.step.dependOn(b.getInstallStep());
    b.step("test-wallpaper-codec", "Test the native wallpaper decoder against Pillow and hand-written PNGs").dependOn(&wallpaper_codec_check.step);
    const classic_capture = b.createModule(.{
        .root_source_file = b.path("src/classic_capture_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    classic_capture.addImport("wayland", wayland);
    classic_capture.addImport("platform", ctx.platform_mod);
    classic_capture.addImport("c", ctx.c.libc);
    classic_capture.addImport("c_png", ctx.c.png);
    classic_capture.linkSystemLibrary("png16", .{});
    classic_capture.linkSystemLibrary("wayland-server", .{});
    const run_classic_capture = b.addRunArtifact(b.addTest(.{ .root_module = classic_capture, .filters = &.{"classic prompt"} }));
    test_step.dependOn(&run_classic_capture.step);
    b.step("test-classic-prompt-capture", "Fence asynchronous classic screenshot delivery").dependOn(&run_classic_capture.step);
    // Capture destinations: XDG resolution, local-time filenames and
    // collision-safe allocation, shared by screenshots and recordings.
    const capture_destination_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/capture/destination.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    capture_destination_tests.root_module.addImport("platform", ctx.platform_mod);
    capture_destination_tests.root_module.addImport("c", ctx.c.libc);
    const run_capture_destination_tests = b.addRunArtifact(capture_destination_tests);
    test_step.dependOn(&run_capture_destination_tests.step);
    b.step("test-capture-destination", "Test XDG capture destinations, filenames and collision allocation").dependOn(&run_capture_destination_tests.step);
    // Dependency-module tests are not collected by the executable's test root.
    const ime_adapter_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/app_kit/window_text_input.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    ime_adapter_tests.root_module.addImport("wayland", wayland);
    ime_adapter_tests.root_module.linkSystemLibrary("wayland-client", .{});
    const run_ime_adapter_tests = b.addRunArtifact(ime_adapter_tests);
    test_step.dependOn(&run_ime_adapter_tests.step);
    b.step("test-app-kit-ime", "Test shared IME batch delivery and cursor boundaries").dependOn(&run_ime_adapter_tests.step);
    // Real Cairo SOURCE operations at a shared fractional titlebar edge.
    const appkit_seam_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/appkit_fractional_seam_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    appkit_seam_tests.root_module.linkSystemLibrary("cairo", .{});
    const run_appkit_seam_tests = b.addRunArtifact(appkit_seam_tests);
    test_step.dependOn(&run_appkit_seam_tests.step);
    b.step("test-appkit-fractional-seam", "Test real Cairo fractional titlebar raster and damage partition").dependOn(&run_appkit_seam_tests.step);
    const shared_ui_tests = b.addTest(.{ .root_module = ui_mod });
    const glyph_blend_tests = b.addTest(.{ .root_module = ui_mod, .filters = &.{"clipped glyph groups"} });
    const run_glyph_blend_tests = b.addSystemCommand(&.{"env"});
    run_glyph_blend_tests.addArtifactArg(glyph_blend_tests);
    b.step("test-glyph-blend", "Exercise scalar and wide glyph blending and signed clip bounds").dependOn(&run_glyph_blend_tests.step);
    const shared_config_tests = b.addTest(.{ .root_module = config_mod });
    const shared_dbus_tests = b.addTest(.{ .root_module = dbus_mod });
    const run_shared_ui_tests = b.addSystemCommand(&.{"env"});
    run_shared_ui_tests.addArtifactArg(shared_ui_tests);
    const run_shared_config_tests = b.addSystemCommand(&.{"env"});
    run_shared_config_tests.addArtifactArg(shared_config_tests);
    const run_shared_dbus_tests = b.addRunArtifact(shared_dbus_tests);
    test_step.dependOn(&run_shared_ui_tests.step);
    test_step.dependOn(&run_shared_config_tests.step);
    b.step("test-config", "Run configuration parsing and persistence tests").dependOn(&run_shared_config_tests.step);
    // Explicit disposable workspace import file/worker qualification.
    const native_workspace_loader = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/native_workspace_loader.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    native_workspace_loader.root_module.addImport("config", config_mod);
    native_workspace_loader.root_module.addImport("platform", ctx.platform_mod);
    const run_native_workspace_loader = b.addRunArtifact(native_workspace_loader);
    test_step.dependOn(&run_native_workspace_loader.step);
    b.step("test-native-workspace-loader", "Test explicit regular-file workspace import worker and one-use admission").dependOn(&run_native_workspace_loader.step);
    test_step.dependOn(&run_shared_dbus_tests.step);
    const dbus_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/dbus_tests.zig"),
        .link_libc = true,
        .target = target,
        .optimize = optimize,
    }) });
    dbus_tests.root_module.addImport("wayland", wayland);
    dbus_tests.root_module.addImport("platform", ctx.platform_mod);
    dbus_tests.root_module.linkSystemLibrary("wayland-server", .{});
    dbus_tests.root_module.addCSourceFile(.{ .file = b.path("src/polkit/native.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    dbus_tests.root_module.linkSystemLibrary("pthread", .{});
    const run_dbus_tests = b.addRunArtifact(dbus_tests);
    test_step.dependOn(&run_dbus_tests.step);
    const dbus_service = b.addExecutable(.{
        .name = "dbus-test-service",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/dbus_test_service.zig"), .target = target, .optimize = optimize, .link_libc = true }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    dbus_service.root_module.addImport("wayland", wayland);
    dbus_service.root_module.addImport("platform", ctx.platform_mod);
    dbus_service.root_module.linkSystemLibrary("wayland-server", .{});
    const dbus_integration = b.addSystemCommand(&.{"python3"});
    dbus_integration.addFileArg(b.path("tests/dbus.py"));
    dbus_integration.addArtifactArg(dbus_service);
    const dbus_step = b.step("test-dbus", "Test D-Bus codec and real private-bus client/service");
    dbus_step.dependOn(&run_shared_dbus_tests.step);
    dbus_step.dependOn(&run_dbus_tests.step);
    dbus_step.dependOn(&dbus_integration.step);

    const secret_vault_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/secret_vault_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    secret_vault_tests.root_module.addImport("platform", ctx.platform_mod);
    secret_vault_tests.root_module.addImport("dbus", dbus_mod);
    secret_vault_tests.root_module.linkSystemLibrary("sodium", .{});
    secret_vault_tests.root_module.linkSystemLibrary("crypto", .{});
    secret_vault_tests.root_module.addCSourceFile(.{ .file = b.path("src/secret_service/session_handshake.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    secret_vault_tests.root_module.addCSourceFile(.{ .file = b.path("src/secret_service/session_cipher.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    // Independent login-manager observation parser tests in both build modes.
    const authority_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/session/authority_observation.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    authority_tests.root_module.addImport("dbus", dbus_mod);
    b.step("test-secret-authority-observation", "Test checked login owner, session path and generation observations").dependOn(&b.addRunArtifact(authority_tests).step);

    const authority_grant_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/secret_authority_grant_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    authority_grant_tests.root_module.addImport("dbus", dbus_mod);
    b.step("test-secret-authority-grant", "Test one-use lease-bound authority challenge and checked synthetic observations").dependOn(&b.addRunArtifact(authority_grant_tests).step);

    // Disposable private-bus login observation transport; no installed
    // executable, actual system bus or positive input authority.
    const authority_observer_fixture = b.addExecutable(.{
        .name = "rediwm-secret-authority-observer-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/secret_authority_observer_fixture_main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    authority_observer_fixture.root_module.addImport("platform", ctx.platform_mod);
    authority_observer_fixture.root_module.addImport("dbus", dbus_mod);
    authority_observer_fixture.root_module.addImport("wayland", wayland);
    authority_observer_fixture.root_module.linkSystemLibrary("wayland-server", .{});
    authority_observer_fixture.root_module.addImport("c", ctx.c.libc);
    authority_observer_fixture.root_module.addCSourceFile(.{
        .file = b.path("src/secret_service/supervisor_spawn.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
    });
    const observer_offline = b.addSystemCommand(&.{"python3"});
    observer_offline.addFileArg(b.path("tests/secret_authority_observer.py"));
    observer_offline.addArtifactArg(authority_observer_fixture);
    observer_offline.addArg("--offline");
    b.step("test-secret-observer-revocation", "Exercise supervisor revocation without a bus").dependOn(&observer_offline.step);
    const authority_observer_run = b.addSystemCommand(&.{"python3"});
    authority_observer_run.addFileArg(b.path("tests/secret_authority_observer.py"));
    authority_observer_run.addArtifactArg(authority_observer_fixture);
    b.step("test-secret-authority-observer", "Qualify actual private D-Bus owner and selected login observation transport").dependOn(&authority_observer_run.step);

    const secret_vault_step = b.step("test-secret-vault", "Test encrypted vault snapshots and atomic storage");
    secret_vault_step.dependOn(&b.addRunArtifact(secret_vault_tests).step);
    // Keep the original filesystem helper tests when the vault imports the
    // shared platform module instead of importing its source a second time.
    const vault_fs_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/platform/fs.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    secret_vault_step.dependOn(&b.addRunArtifact(vault_fs_tests).step);

    const daemon_fixture = b.addExecutable(.{
        .name = "rediwm-secret-vault-daemon-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/secret_vault_daemon_fixture_main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    daemon_fixture.root_module.addImport("platform", ctx.platform_mod);
    daemon_fixture.root_module.addImport("dbus", dbus_mod);
    daemon_fixture.root_module.addImport("wayland", wayland);
    daemon_fixture.root_module.linkSystemLibrary("wayland-server", .{});
    daemon_fixture.root_module.linkSystemLibrary("sodium", .{});
    daemon_fixture.root_module.linkSystemLibrary("crypto", .{});
    daemon_fixture.root_module.addCSourceFile(.{ .file = b.path("src/secret_service/session_handshake.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    daemon_fixture.root_module.addCSourceFile(.{ .file = b.path("src/secret_service/session_cipher.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    const provider_runner = b.addExecutable(.{
        .name = "rediwm-secret-service",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/secret_worker_main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    provider_runner.root_module.addImport("platform", ctx.platform_mod);
    provider_runner.root_module.addImport("dbus", dbus_mod);
    provider_runner.root_module.addImport("wayland", wayland);
    provider_runner.root_module.linkSystemLibrary("wayland-server", .{});
    provider_runner.root_module.linkSystemLibrary("sodium", .{});
    provider_runner.root_module.linkSystemLibrary("crypto", .{});
    provider_runner.root_module.addCSourceFile(.{ .file = b.path("src/secret_service/session_handshake.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    provider_runner.root_module.addCSourceFile(.{ .file = b.path("src/secret_service/session_cipher.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    provider_runner.root_module.addCSourceFile(.{ .file = b.path("src/secret_service/login_relay.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    const provider_check = b.addSystemCommand(&.{"python3"});
    provider_check.addFileArg(b.path("tests/secret_provider.py"));
    provider_check.addArtifactArg(provider_runner);
    b.step("test-secret-provider", "Exercise the installed provider core on a private user bus").dependOn(&provider_check.step);
    daemon_fixture.root_module.addCSourceFile(.{ .file = b.path("src/secret_service/prompt_spawn_fixture.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    const daemon_bus = b.addSystemCommand(&.{"python3"});
    daemon_bus.addFileArg(b.path("tests/secret_vault_daemon.py"));
    daemon_bus.addArtifactArg(daemon_fixture);
    b.step("test-secret-vault-daemon-bus", "Qualify the synthetic vault-backed daemon on a private bus").dependOn(&daemon_bus.step);
    const daemon_controlled = b.addSystemCommand(&.{"python3"});
    daemon_controlled.addFileArg(b.path("tests/secret_vault_daemon.py"));
    daemon_controlled.addArtifactArg(daemon_fixture);
    daemon_controlled.addArg("--controlled");
    b.step("test-secret-vault-controlled", "Qualify the synthetic vault daemon and owned prompt with private lifecycle control").dependOn(&daemon_controlled.step);
    const secret_supervisor_fixture = b.addExecutable(.{
        .name = "rediwm-secret-supervisor-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/secret_supervisor_fixture_main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    secret_supervisor_fixture.root_module.addImport("platform", ctx.platform_mod);
    secret_supervisor_fixture.root_module.addImport("c", ctx.c.libc);
    secret_supervisor_fixture.root_module.addImport("dbus", dbus_mod);
    secret_supervisor_fixture.root_module.addImport("wayland", wayland);
    secret_supervisor_fixture.root_module.linkSystemLibrary("wayland-server", .{});
    secret_supervisor_fixture.root_module.addCSourceFile(.{
        .file = b.path("src/secret_service/supervisor_spawn.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
    });
    const daemon_supervised = b.addSystemCommand(&.{"python3"});
    daemon_supervised.addFileArg(b.path("tests/secret_vault_daemon.py"));
    daemon_supervised.addArtifactArg(daemon_fixture);
    daemon_supervised.addArg("--supervised");
    daemon_supervised.addArtifactArg(secret_supervisor_fixture);
    b.step("test-secret-vault-supervised", "Qualify noninstalled session-owner custody and provider startup").dependOn(&daemon_supervised.step);
    const daemon_session_loop = b.addSystemCommand(&.{"python3"});
    daemon_session_loop.addFileArg(b.path("tests/secret_vault_daemon.py"));
    daemon_session_loop.addArtifactArg(daemon_fixture);
    daemon_session_loop.addArg("--session-loop");
    daemon_session_loop.addArtifactArg(secret_supervisor_fixture);
    b.step("test-secret-vault-session-loop", "Qualify actual login supervisor lifecycle with private disposable peers").dependOn(&daemon_session_loop.step);
    const daemon_libsecret = b.addSystemCommand(&.{"python3"});
    daemon_libsecret.addFileArg(b.path("tests/secret_vault_daemon.py"));
    daemon_libsecret.addArtifactArg(daemon_fixture);
    daemon_libsecret.addArg("--libsecret");
    b.step("test-secret-vault-libsecret", "Qualify real libsecret with encrypted synthetic vault records").dependOn(&daemon_libsecret.step);

    const prompt_fixture = b.addExecutable(.{
        .name = "rediwm-secret-prompt-transport-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/secret_prompt_transport_fixture_main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    prompt_fixture.root_module.addImport("platform", ctx.platform_mod);
    prompt_fixture.root_module.linkSystemLibrary("sodium", .{});
    const prompt_test = b.addSystemCommand(&.{"python3"});
    prompt_test.addFileArg(b.path("tests/secret_prompt_transport.py"));
    prompt_test.addArtifactArg(prompt_fixture);
    b.step("test-secret-prompt-transport", "Qualify the private synthetic prompt pipe").dependOn(&prompt_test.step);

    const editor_fixture = b.addExecutable(.{
        .name = "rediwm-private-editor-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/secret_editor_fixture_main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    editor_fixture.root_module.addImport("platform", ctx.platform_mod);
    const editor_test = b.addSystemCommand(&.{"python3"});
    editor_test.addFileArg(b.path("tests/secret_private_editor.py"));
    editor_test.addArtifactArg(editor_fixture);
    b.step("test-secret-private-editor", "Exec isolated synthetic editor and worker with separate descriptors").dependOn(&editor_test.step);

    const prompt_ui_fixture = b.addExecutable(.{
        .name = "rediwm-secret-prompt-ui-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/secret_prompt_ui_fixture_main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    prompt_ui_fixture.root_module.addImport("platform", ctx.platform_mod);
    prompt_ui_fixture.root_module.addImport("app_kit", ctx.app_kit_mod);
    inline for (.{ "wayland-client", "xkbcommon", "sodium", "cairo", "freetype2", "harfbuzz", "fontconfig" }) |name|
        prompt_ui_fixture.root_module.linkSystemLibrary(name, .{});
    b.step("build-secret-prompt-ui-fixture", "Build the noninstalled graphical prompt fixture").dependOn(&prompt_ui_fixture.step);
    const prompt_ui = b.addSystemCommand(&.{"python3"});
    prompt_ui.addFileArg(b.path("tests/secret_prompt_ui_fixture.py"));
    prompt_ui.addArtifactArg(prompt_fixture);
    prompt_ui.addArtifactArg(prompt_ui_fixture);
    b.step("test-secret-prompt-ui", "Manually qualify the disposable graphical prompt").dependOn(&prompt_ui.step);
    const daemon_prompt_ui = b.addSystemCommand(&.{"python3"});
    daemon_prompt_ui.addFileArg(b.path("tests/secret_vault_daemon.py"));
    daemon_prompt_ui.addArtifactArg(daemon_fixture);
    daemon_prompt_ui.addArtifactArg(prompt_ui_fixture);
    b.step("test-secret-vault-daemon-ui", "Manually qualify graphical unlock on the private fixture bus").dependOn(&daemon_prompt_ui.step);
    const owned_prompt_ui = b.addSystemCommand(&.{"python3"});
    owned_prompt_ui.addFileArg(b.path("tests/secret_vault_daemon.py"));
    owned_prompt_ui.addArtifactArg(daemon_fixture);
    owned_prompt_ui.addArtifactArg(prompt_ui_fixture);
    owned_prompt_ui.addArg("--owned");
    b.step("test-secret-vault-owned-prompt", "Manually qualify private daemon prompt child ownership and retirement").dependOn(&owned_prompt_ui.step);

    const secret_provider_probe_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/secret_provider_probe_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    secret_provider_probe_tests.root_module.addImport("wayland", wayland);
    secret_provider_probe_tests.root_module.addImport("platform", ctx.platform_mod);
    secret_provider_probe_tests.root_module.addImport("dbus", dbus_mod);
    secret_provider_probe_tests.root_module.linkSystemLibrary("wayland-server", .{});
    const provider_probe_step = b.step("test-secret-provider-probe", "Test the non-activating Secret Service provider probe");
    provider_probe_step.dependOn(&b.addRunArtifact(secret_provider_probe_tests).step);
    const provider_probe_fixture = b.addExecutable(.{
        .name = "rediwm-provider-probe-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/secret_provider_probe_main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    provider_probe_fixture.root_module.addImport("wayland", wayland);
    provider_probe_fixture.root_module.addImport("platform", ctx.platform_mod);
    provider_probe_fixture.root_module.addImport("dbus", dbus_mod);
    provider_probe_fixture.root_module.linkSystemLibrary("wayland-server", .{});
    const provider_probe_bus = b.addSystemCommand(&.{"python3"});
    provider_probe_bus.addFileArg(b.path("tests/secret_provider_probe.py"));
    provider_probe_bus.addArtifactArg(provider_probe_fixture);
    provider_probe_step.dependOn(&provider_probe_bus.step);

    const secret_service_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/secret_service_tests.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const run_secret_service_tests = b.addRunArtifact(secret_service_tests);
    test_step.dependOn(&run_secret_service_tests.step);
    b.step("test-secret-service", "Test Secret Service fixture state and wire behavior").dependOn(&run_secret_service_tests.step);
    const secret_service_fixture = b.addExecutable(.{
        .name = "rediwm-secret-service-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/secret_service_fixture_main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    secret_service_fixture.root_module.addImport("platform", ctx.platform_mod);
    secret_service_fixture.root_module.addImport("dbus", dbus_mod);
    secret_service_fixture.root_module.addImport("wayland", wayland);
    secret_service_fixture.root_module.linkSystemLibrary("wayland-server", .{});
    const run_secret_service_bus = b.addSystemCommand(&.{"python3"});
    run_secret_service_bus.addFileArg(b.path("tests/secret_service.py"));
    run_secret_service_bus.addArtifactArg(secret_service_fixture);
    b.step("test-secret-service-bus", "Run the noninstalled Secret Service fixture on a private bus").dependOn(&run_secret_service_bus.step);
    const run_secret_service_libsecret = b.addSystemCommand(&.{"python3"});
    run_secret_service_libsecret.addFileArg(b.path("tests/secret_service.py"));
    run_secret_service_libsecret.addArtifactArg(secret_service_fixture);
    run_secret_service_libsecret.addArg("--libsecret");
    b.step("test-secret-service-libsecret", "Round trip a synthetic item through libsecret on a private bus").dependOn(&run_secret_service_libsecret.step);

    const notify_fixture = b.addExecutable(.{
        .name = "notification-client-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/notify_client_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    notify_fixture.root_module.addImport("dbus", dbus_mod);
    notify_fixture.root_module.addImport("wayland", wayland);
    const notify_checks = b.addSystemCommand(&.{ "dbus-run-session", "--", "env", "REDIWM_PRIVATE_NOTIFY_TEST=1" });
    notify_checks.addArtifactArg(notify_fixture);
    const notify_step = b.step("test-notification-client", "Test native notification delivery on an isolated D-Bus session");
    const notify_unit_tests = b.addTest(.{ .root_module = dbus_mod, .filters = &.{ "Notify encodes", "queue limits" } });
    notify_step.dependOn(&b.addRunArtifact(notify_unit_tests).step);
    notify_step.dependOn(&notify_checks.step);
    const notify_builtin = b.addSystemCommand(&.{ "dbus-run-session", "--", "python3" });
    notify_builtin.addFileArg(b.path("tests/native_notifications.py"));
    notify_builtin.addArtifactArg(notify_fixture);
    notify_builtin.step.dependOn(b.getInstallStep());
    b.step("test-notification-client-builtin", "Test the native client against RediWM's built-in daemon").dependOn(&notify_builtin.step);
    dbus_step.dependOn(&notify_checks.step);

    const polkit_service = b.addExecutable(.{
        .name = "polkit-test-service",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/polkit_test_service.zig"), .target = target, .optimize = optimize, .link_libc = true }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    polkit_service.root_module.addImport("wayland", wayland);
    polkit_service.root_module.addImport("ui", ui_mod);
    polkit_service.root_module.addImport("i18n", i18n_mod);
    polkit_service.root_module.addImport("c", ctx.c.libc);
    polkit_service.root_module.addImport("platform", ctx.platform_mod);
    polkit_service.root_module.linkSystemLibrary("wayland-server", .{});
    polkit_service.root_module.addCSourceFile(.{ .file = b.path("src/polkit/native.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    polkit_service.root_module.linkSystemLibrary("pthread", .{});
    const polkit_manual = b.addRunArtifact(polkit_service);
    polkit_manual.addPassthruArgs();
    b.step("run-polkit-test-agent", "Run the noninstalled polkit test agent (-- --terminal for manual authentication)").dependOn(&polkit_manual.step);
    const polkit_integration = b.addSystemCommand(&.{"python3"});
    polkit_integration.addFileArg(b.path("tests/polkit.py"));
    polkit_integration.addArtifactArg(polkit_service);
    const polkit_step = b.step("test-polkit", "Test polkit registration on a private bus without credentials");
    polkit_step.dependOn(&run_dbus_tests.step);
    polkit_step.dependOn(&polkit_integration.step);
    const polkit_ui = b.addSystemCommand(&.{"python3"});
    polkit_ui.addFileArg(b.path("tests/polkit_dialog.py"));
    polkit_ui.step.dependOn(b.getInstallStep());
    b.step("test-polkit-ui", "Test native authentication UI on a private bus and headless output").dependOn(&polkit_ui.step);

    const tray_integration = b.addSystemCommand(&.{"python3"});
    tray_integration.addFileArg(b.path("tests/tray.py"));
    tray_integration.step.dependOn(b.getInstallStep());
    b.step("test-tray", "Test application tray icons and D-Bus context menus on a private bus").dependOn(&tray_integration.step);

    const notif_integration = b.addSystemCommand(&.{"python3"});
    notif_integration.addFileArg(b.path("tests/notifications.py"));
    const notif_step = b.step("test-notifications", "Test notifications daemon, D-Bus service, and IPC");
    notif_step.dependOn(&notif_integration.step);

    const chooser_integration = b.addSystemCommand(&.{"python3"});
    chooser_integration.addFileArg(b.path("tests/file_chooser.py"));
    chooser_integration.step.dependOn(b.getInstallStep());
    b.step("test-file-chooser", "Test Open/Save dialogs and portal preferences on a private bus").dependOn(&chooser_integration.step);

    const gtk_controls_integration = b.addSystemCommand(&.{"python3"});
    gtk_controls_integration.addFileArg(b.path("tests/gtk_window_controls.py"));
    gtk_controls_integration.addArtifactArg(settings_helper);
    b.step("test-gtk-window-controls", "Verify GTK window controls with an isolated GSettings backend").dependOn(&gtk_controls_integration.step);

    const proxy_store = b.addSystemCommand(&.{"python3"});
    proxy_store.addFileArg(b.path("tests/proxy_store.py"));
    proxy_store.addArtifactArg(settings_helper);
    b.step("test-proxy-store", "Test that the proxy is stored in order, with an isolated GSettings backend").dependOn(&proxy_store.step);

    const settings_portal_integration = b.addSystemCommand(&.{"python3"});
    settings_portal_integration.addFileArg(b.path("tests/settings_portal.py"));
    const settings_portal_step = b.step("test-settings-portal", "Test the dark_mode Settings portal backend on a private bus");
    settings_portal_step.dependOn(&settings_portal_integration.step);
    const screensaver_integration = b.addSystemCommand(&.{"python3"});
    screensaver_integration.addFileArg(b.path("tests/screensaver_inhibit.py"));
    screensaver_integration.step.dependOn(b.getInstallStep());
    b.step("test-screensaver", "Test org.freedesktop.ScreenSaver idle inhibition on a private bus").dependOn(&screensaver_integration.step);

    const power_integration = b.addSystemCommand(&.{"python3"});
    power_integration.addFileArg(b.path("tests/power.py"));
    power_integration.step.dependOn(b.getInstallStep());
    const power_step = b.step("test-power", "Test poweroff/reboot/suspend against a private mock logind");
    power_step.dependOn(&power_integration.step);
    const authority_power = b.addSystemCommand(&.{"python3"});
    authority_power.addFileArg(b.path("tests/power.py"));
    authority_power.addArg("--authority-observation");
    authority_power.step.dependOn(b.getInstallStep());
    b.step("test-power-authority-observation", "Qualify actual selected session path and owner replacement on private mock logind").dependOn(&authority_power.step);

    const power_profiles_integration = b.addSystemCommand(&.{"python3"});
    power_profiles_integration.addFileArg(b.path("tests/power_profiles.py"));
    power_profiles_integration.step.dependOn(b.getInstallStep());
    const power_profiles_step = b.step("test-power-profiles", "Test the power profile OSD against a private fake PowerProfiles daemon");
    power_profiles_step.dependOn(&power_profiles_integration.step);

    const layout_autosave_integration = b.addSystemCommand(&.{"python3"});
    layout_autosave_integration.addFileArg(b.path("tests/layout_autosave.py"));
    const layout_autosave_step = b.step("test-layout-autosave", "Test periodic layout autosave and startup restore");
    layout_autosave_step.dependOn(&layout_autosave_integration.step);

    const dm_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/dm/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    dm_tests.root_module.addImport("install_paths", ctx.layout.options);
    dm_tests.root_module.addImport("c", ctx.c.libc);
    dm_tests.root_module.addImport("platform", ctx.platform_mod);
    dm_tests.root_module.addImport("dm_ipc", dm_ipc_mod);
    dm_tests.root_module.addImport("wayland_sessions", ws_mod);
    dm_tests.root_module.linkSystemLibrary("pam", .{});
    dm_tests.root_module.addCSourceFile(.{ .file = b.path("src/dm/pam.c"), .flags = &.{"-std=c11"} });
    const run_dm_tests = b.addRunArtifact(dm_tests);
    if (ctx.login_session and ctx.display_manager) test_step.dependOn(&run_dm_tests.step);
    const dm_step = b.step("test-dm", "Run unit tests for rediwm-dm");
    dm_step.dependOn(&run_dm_tests.step);

    const session_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/session_main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    session_tests.root_module.addImport("wayland", wayland);
    session_tests.root_module.linkSystemLibrary("wayland-server", .{});
    const run_session_tests = b.addRunArtifact(session_tests);
    if (ctx.login_session) test_step.dependOn(&run_session_tests.step);
    const rediwm_session_step = b.step("test-rediwm-session", "Test the login supervisor's publication, crash-restart loop and bus calls");
    rediwm_session_step.dependOn(&run_session_tests.step);
    const rediwm_session_integration = b.addSystemCommand(&.{"python3"});
    rediwm_session_integration.addFileArg(b.path("tests/rediwm_session.py"));
    rediwm_session_integration.addArtifactArg(session_supervisor);
    rediwm_session_step.dependOn(&rediwm_session_integration.step);
    const session_services = b.addSystemCommand(&.{"python3"});
    session_services.addFileArg(b.path("tests/session_services.py"));
    session_services.addArtifactArg(session_supervisor);
    rediwm_session_step.dependOn(&session_services.step);
    const session_bus = b.addSystemCommand(&.{"python3"});
    session_bus.addFileArg(b.path("tests/session_bus.py"));
    session_bus.addArtifactArg(session_supervisor);
    rediwm_session_step.dependOn(&session_bus.step);
    const session_readiness = b.addSystemCommand(&.{"python3"});
    session_readiness.addFileArg(b.path("tests/session_readiness.py"));
    session_readiness.step.dependOn(b.getInstallStep());
    rediwm_session_step.dependOn(&session_readiness.step);
    const notification_services = b.addSystemCommand(&.{"python3"});
    notification_services.addFileArg(b.path("tests/notification_services.py"));
    notification_services.step.dependOn(b.getInstallStep());
    rediwm_session_step.dependOn(&notification_services.step);
    const app_activation = b.addSystemCommand(&.{"python3"});
    app_activation.addFileArg(b.path("tests/app_activation.py"));
    app_activation.step.dependOn(b.getInstallStep());
    b.step("test-app-activation", "Test application Activate/Open and Exec fallback on a private bus").dependOn(&app_activation.step);
    const lifecycle_tests = b.addTest(.{ .root_module = ui_tests_module, .filters = &.{"lifecycle"} });
    const run_lifecycle_tests = b.addRunArtifact(lifecycle_tests);
    b.step("test-lifecycle", "Check callback ownership under allocation failure").dependOn(&run_lifecycle_tests.step);
    test_step.dependOn(&run_ui_tests.step);
    const control_band_tests = b.addTest(.{ .root_module = ui_tests_module, .filters = &.{"window control band"} });
    b.step("test-window-control-band", "Check the control band stacking and input routing").dependOn(&b.addRunArtifact(control_band_tests).step);
    const chip_look_tests = b.addTest(.{ .root_module = ui_tests_module, .filters = &.{"soft taskbar chips"} });
    b.step("test-taskbar-chip-look", "Check the soft taskbar chip raster").dependOn(&b.addRunArtifact(chip_look_tests).step);
    const panel_tests = b.addTest(.{ .root_module = ui_tests_module, .filters = &.{"transfers panel"} });
    b.step("test-transfers-panel", "Paint the Transfers panel and icon off screen").dependOn(&b.addRunArtifact(panel_tests).step);
    const workflow_tests = b.addTest(.{ .root_module = ui_tests_module, .filters = &.{"flow."} });
    b.step("test-flow", "Test workflow rules, block order, and triggers").dependOn(&b.addRunArtifact(workflow_tests).step);
    const theme_editor_tests = b.addTest(.{ .root_module = ui_tests_module, .filters = &.{ "theme_editor.", "widget_factory." } });
    b.step("test-theme-editor", "Test the theme editor and the widget factory").dependOn(&b.addRunArtifact(theme_editor_tests).step);
    const start_menu_view_tests = b.addTest(.{ .root_module = ui_tests_module, .filters = &.{ "start menu views", "hover reveals", "running app's windows", "centered launcher", "Start preview" } });
    b.step("test-start-menu-view", "Paint the start menu's views off screen").dependOn(&b.addRunArtifact(start_menu_view_tests).step);
    const lock_tests = b.addTest(.{ .root_module = ui_tests_module, .filters = &.{ "lock ", "greeter " } });
    const run_lock_tests = b.addRunArtifact(lock_tests);
    const lock_step = b.step("test-lock", "Test lock isolation, password editing, rendering, PAM outcomes and the rediwm-dm greeter");
    lock_step.dependOn(&run_lock_tests.step);
    const auth_tests = b.addExecutable(.{ .name = "auth-tests", .root_module = b.createModule(.{ .target = target, .optimize = .debug, .link_libc = true }) });
    auth_tests.root_module.addCSourceFile(.{ .file = b.path("tests/auth_test.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    // For the headers: the test defines the PAM functions itself.
    auth_tests.root_module.linkSystemLibrary("pam", .{});
    const run_auth_tests = b.addRunArtifact(auth_tests);
    lock_step.dependOn(&run_auth_tests.step);
    test_step.dependOn(&run_auth_tests.step);
    const clock_tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/clock_tests.zig"), .target = target, .optimize = optimize, .link_libc = true }) });
    clock_tests.root_module.addImport("wayland", wayland);
    inline for (.{ "wayland-client", "xkbcommon" }) |lib| clock_tests.root_module.linkSystemLibrary(lib, .{});
    const run_clock_tests = b.addRunArtifact(clock_tests);
    test_step.dependOn(&run_clock_tests.step);
    b.step("test-clock", "Test world clocks, alarms, timer and stopwatch").dependOn(&run_clock_tests.step);
    const editor_tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/editor_tests.zig"), .target = target, .optimize = optimize, .link_libc = true }) });
    editor_tests.root_module.addImport("wayland", wayland);
    editor_tests.root_module.addImport("key_file", ctx.key_file_mod);
    inline for (.{ "pangocairo", "xkbcommon", "wayland-client" }) |lib| editor_tests.root_module.linkSystemLibrary(lib, .{});
    const run_editor_tests = b.addSystemCommand(&.{"env"});
    run_editor_tests.addArtifactArg(editor_tests);
    test_step.dependOn(&run_editor_tests.step);
    b.step("test-editor", "Test text document editing and saving").dependOn(&run_editor_tests.step);

    const images_tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/images_tests.zig"), .target = target, .optimize = optimize, .link_libc = true }) });
    images_tests.root_module.linkSystemLibrary("xkbcommon", .{});
    support.linkPixbuf(images_tests.root_module);
    const run_images_tests = b.addSystemCommand(&.{"env"});
    if (image_worker) |worker| run_images_tests.addPrefixedArtifactArg("REDIWM_TEST_IMAGE_DECODE=", worker);
    run_images_tests.addArtifactArg(images_tests);
    test_step.dependOn(&run_images_tests.step);
    const test_images_step = b.step("test-images", "Test image viewer geometry and loading");
    test_images_step.dependOn(&run_images_tests.step);

    const pdf_tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/pdf_tests.zig"), .target = target, .optimize = optimize, .link_libc = true }) });
    inline for (.{ "poppler-glib", "cairo", "gobject-2.0", "glib-2.0", "xkbcommon" }) |lib| pdf_tests.root_module.linkSystemLibrary(lib, .{});
    const run_pdf_tests = b.addRunArtifact(pdf_tests);
    test_step.dependOn(&run_pdf_tests.step);
    const test_pdf_step = b.step("test-pdf", "Test PDF document loading, geometry and rendering");
    test_pdf_step.dependOn(&run_pdf_tests.step);

    const files_tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/files_tests.zig"), .target = target, .optimize = optimize, .link_libc = true }) });
    files_tests.root_module.linkSystemLibrary("xkbcommon", .{});
    support.linkPixbuf(files_tests.root_module);
    files_tests.root_module.linkSystemLibrary("libarchive", .{});
    files_tests.root_module.addImport("c_archive", ctx.c.archive);
    files_tests.root_module.addImport("dbus", dbus_mod);
    files_tests.root_module.addImport("wayland", ctx.wayland);
    addThumbCodec(b, files_tests.root_module);
    addVolumes(b, files_tests.root_module, ctx.dbus_mod, ctx.wayland, ctx.platform_mod);
    addFilesTerminal(b, files_tests.root_module, true);
    const run_files_tests = b.addSystemCommand(&.{"env"});
    if (image_worker) |worker| run_files_tests.addPrefixedArtifactArg("REDIWM_TEST_IMAGE_DECODE=", worker);
    run_files_tests.addArtifactArg(files_tests);
    test_step.dependOn(&run_files_tests.step);
    b.step("test-files", "Test Files editing, navigation, transfers and layout").dependOn(&run_files_tests.step);

    // Keep performance measurements out of the normal test suite. Reuse the
    // Files test module and its dependencies, but compile only the benchmark
    // test selected by its name.
    const archive_bench_tests = b.addTest(.{
        .root_module = files_tests.root_module,
        .filters = &.{"archive directory fd benchmark"},
    });
    const run_archive_bench = b.addRunArtifact(archive_bench_tests);
    b.step(
        "bench-files-archive",
        "Benchmark archive extraction directory traversal",
    ).dependOn(&run_archive_bench.step);

    // S5's responsiveness check: the production service under heavy I/O,
    // with this test's thread as three windows' event loop.
    const io_bench_tests = b.addTest(.{
        .root_module = files_tests.root_module,
        .filters = &.{"files io responsiveness benchmark"},
    });
    const run_io_bench = b.addRunArtifact(io_bench_tests);
    run_io_bench.has_side_effects = true;
    b.step(
        "bench-files-io",
        "Measure UI-thread cost of the Files I/O service under heavy I/O (REDIWM_RUN_BENCHMARKS=1)",
    ).dependOn(&run_io_bench.step);

    // The copy path alone (io_copy.execute), without the service.
    const copy_bench_tests = b.addTest(.{
        .root_module = files_tests.root_module,
        .filters = &.{"files copy path benchmark"},
    });
    const run_copy_bench = b.addRunArtifact(copy_bench_tests);
    run_copy_bench.has_side_effects = true;
    b.step(
        "bench-files-copy",
        "Measure the Files copy path per file set and strategy (REDIWM_RUN_BENCHMARKS=1)",
    ).dependOn(&run_copy_bench.step);

    const scope_tests_module = b.createModule(.{ .root_source_file = b.path("src/terminal_scope.zig"), .target = target, .optimize = optimize, .link_libc = true });
    scope_tests_module.addImport("dbus", ctx.dbus_mod);
    scope_tests_module.addImport("wayland", ctx.wayland);
    const scope_tests = b.addRunArtifact(b.addTest(.{ .root_module = scope_tests_module }));
    b.step("test-terminal-scope", "Test shared application scope request encoding").dependOn(&scope_tests.step);
    test_step.dependOn(&scope_tests.step);
    const terminal_integration = b.addSystemCommand(&.{"env"});
    terminal_integration.addPrefixedDirectoryArg("REDIWM_TEST_BIN=", support.installed(.bin, ""));
    terminal_integration.addArg("python3");
    terminal_integration.addFileArg(b.path("tests/files_terminal.py"));
    terminal_integration.step.dependOn(b.getInstallStep());
    const terminal_tests = b.step("test-files-terminal", "Test the Files terminal against isolated PTYs and a headless compositor");
    terminal_tests.dependOn(&run_files_tests.step);
    terminal_tests.dependOn(&terminal_integration.step);
    // Files plays audio in rediwm-player: the real player, with a fixture build
    // whose output is a paced null device, so no host audio is touched.
    const audio_fixture = @import("player.zig").executable(ctx, "rediwm-player-test", true);
    const install_audio_fixture = b.addInstallArtifact(audio_fixture, .{});
    b.step("files-test-fixture", "Install just the paced null-output player for Files tests").dependOn(&install_audio_fixture.step);
    const audio_integration = b.addSystemCommand(&.{"python3"});
    audio_integration.addFileArg(b.path("tests/files_audio.py"));
    audio_integration.addArtifactArg(audio_fixture);
    audio_integration.step.dependOn(b.getInstallStep());
    b.step("test-files-audio", "Test Files with the audio player on a private session bus").dependOn(&audio_integration.step);
    // The player alone as an MPRIS provider, driven by busctl on a private bus.
    const mpris_integration = b.addSystemCommand(&.{"python3"});
    mpris_integration.addFileArg(b.path("tests/player_mpris.py"));
    mpris_integration.addArtifactArg(audio_fixture);
    mpris_integration.addArg("--native-runtime");
    b.step("test-player-mpris", "Test rediwm-player's MPRIS and TrackList interfaces from an independent client").dependOn(&mpris_integration.step);
    const share_picker_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/share_picker_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    test_step.dependOn(&b.addRunArtifact(share_picker_tests).step);
    test_step.dependOn(&run_ipc_tests.step);
    return .{ .test_step = test_step, .ui_tests_module = ui_tests_module, .ipc_tests_module = ipc_tests_module, .files_tests = files_tests, .images_tests = images_tests, .editor_tests = editor_tests, .clock_tests = clock_tests, .pdf_tests = pdf_tests, .session_tests = session_tests, .share_picker_tests = share_picker_tests, .dbus_tests = dbus_tests, .dbus_service = dbus_service, .polkit_service = polkit_service };
}

/// The C fixtures for the scene graph, projection, glass and the owned GLES2 pass.
pub fn addC(ctx: Context, test_step: *std.Build.Step, backend: @import("context.zig").CompositorTests) void {
    const b = ctx.b;
    const target = ctx.target;
    const optimize = ctx.optimize;
    const prompt_spawn_test = b.addExecutable(.{
        .name = "secret-prompt-spawn-test",
        .root_module = b.createModule(.{ .target = target, .optimize = .debug, .link_libc = true }),
    });
    inline for (.{ "src/secret_service/prompt_spawn_fixture.c", "tests/secret_prompt_spawn.c" }) |path|
        prompt_spawn_test.root_module.addCSourceFile(.{ .file = b.path(path), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    const run_prompt_spawn_test = b.addRunArtifact(prompt_spawn_test);
    b.step("test-secret-prompt-spawn", "Test fixture child descriptor ownership").dependOn(&run_prompt_spawn_test.step);
    test_step.dependOn(&run_prompt_spawn_test.step);

    const gpu_timing_tests = b.addExecutable(.{
        .name = "gpu-timing-tests",
        .root_module = b.createModule(.{ .target = target, .optimize = .debug, .link_libc = true }),
    });
    gpu_timing_tests.root_module.addCSourceFile(.{ .file = b.path("src/gpu_timing_test.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    inline for (.{ "wlroots-0.20", "wayland-server", "pixman-1", "egl", "glesv2" }) |lib| {
        gpu_timing_tests.root_module.linkSystemLibrary(lib, .{});
    }
    const run_gpu_timing_tests = b.addRunArtifact(gpu_timing_tests);
    test_step.dependOn(&run_gpu_timing_tests.step);
    b.step("test-gpu-timing", "Test GPU timing query lifetime with a fake driver").dependOn(&run_gpu_timing_tests.step);

    const node_tests = b.addExecutable(.{
        .name = "node-tests",
        .root_module = b.createModule(.{ .target = target, .optimize = .debug, .link_libc = true }),
    });
    node_tests.root_module.addCSourceFile(.{ .file = b.path("src/node_test.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    support.addSceneNodes(node_tests.root_module);
    inline for (.{ "wlroots-0.20", "wayland-server", "pixman-1" }) |lib| {
        node_tests.root_module.linkSystemLibrary(lib, .{});
    }
    const run_node_tests = b.addRunArtifact(node_tests);
    test_step.dependOn(&run_node_tests.step);
    b.step("test-node", "Test the compositor's own scene nodes").dependOn(&run_node_tests.step);

    const switcher_preview_tests = b.addExecutable(.{
        .name = "switcher-preview-tests",
        .root_module = b.createModule(.{ .target = target, .optimize = .debug, .link_libc = true }),
    });
    support.addSceneNodes(switcher_preview_tests.root_module);
    switcher_preview_tests.root_module.addCSourceFiles(.{ .files = &.{ "src/switcher_preview_test.c", "src/switcher_preview.c" }, .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    inline for (.{ "wlroots-0.20", "wayland-server", "pixman-1" }) |lib| {
        switcher_preview_tests.root_module.linkSystemLibrary(lib, .{});
    }
    const run_switcher_preview_tests = b.addRunArtifact(switcher_preview_tests);
    test_step.dependOn(&run_switcher_preview_tests.step);
    b.step("test-switcher-preview", "Test switcher preview fences and buffer lifetime").dependOn(&run_switcher_preview_tests.step);

    const projection_tests = b.addExecutable(.{
        .name = "projection-tests",
        .root_module = b.createModule(.{ .target = target, .optimize = .debug, .link_libc = true }),
    });
    projection_tests.root_module.addCSourceFile(.{ .file = b.path("src/projection_test.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    projection_tests.root_module.addCSourceFile(.{ .file = b.path("src/scene_damage.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    projection_tests.root_module.addCSourceFile(.{ .file = b.path("src/scene_outputs.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    projection_tests.root_module.addCSourceFile(.{ .file = b.path("src/scene_output_collect.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    projection_tests.root_module.addCSourceFile(.{ .file = b.path("src/ribbon.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    support.addSceneNodes(projection_tests.root_module);
    inline for (.{ "wlroots-0.20", "wayland-server", "pixman-1" }) |lib| {
        projection_tests.root_module.linkSystemLibrary(lib, .{});
    }
    const run_projection_tests = b.addRunArtifact(projection_tests);
    test_step.dependOn(&run_projection_tests.step);
    b.step("test-projection", "Test projected damage with headless scene outputs").dependOn(&run_projection_tests.step);

    const color_output_tests = b.addExecutable(.{
        .name = "color-output-tests",
        .root_module = b.createModule(.{ .target = target, .optimize = .debug, .link_libc = true }),
    });
    const color_xml = @import("protocols.zig").systemProtocol(b, "staging/color-management/color-management-v1.xml");
    const color_header = b.addSystemCommand(&.{ "wayland-scanner", "client-header" });
    color_header.addFileArg(color_xml);
    color_output_tests.root_module.addIncludePath(color_header.addOutputFileArg("color-management-v1-client-protocol.h").dirname());
    const color_code = b.addSystemCommand(&.{ "wayland-scanner", "private-code" });
    color_code.addFileArg(color_xml);
    color_output_tests.root_module.addCSourceFile(.{ .file = color_code.addOutputFileArg("color-management-v1-protocol.c") });
    color_output_tests.root_module.addCSourceFiles(.{ .files = &.{ "src/scene_outputs_test.c", "src/scene_outputs.c" }, .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    inline for (.{ "wlroots-0.20", "wayland-server", "wayland-client", "pixman-1" }) |lib| {
        color_output_tests.root_module.linkSystemLibrary(lib, .{});
    }
    const run_color_output_tests = b.addRunArtifact(color_output_tests);
    test_step.dependOn(&run_color_output_tests.step);
    b.step("test-color-output", "Test that clients hear of output image description changes").dependOn(&run_color_output_tests.step);

    const glass_tests = b.addExecutable(.{
        .name = "glass-tests",
        .root_module = b.createModule(.{ .target = target, .optimize = .debug, .link_libc = true }),
    });
    glass_tests.root_module.addCSourceFile(.{ .file = b.path("src/glass_test.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    inline for (.{ "wlroots-0.20", "wayland-server", "pixman-1", "egl", "glesv2" }) |lib| {
        glass_tests.root_module.linkSystemLibrary(lib, .{});
    }
    glass_tests.root_module.addCSourceFiles(.{ .files = &support.projection_sources, .flags = &.{ "-std=c11", "-Wall", "-Wextra" } });
    glass_tests.root_module.addCSourceFile(.{ .file = b.path("src/scene_damage.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    glass_tests.root_module.addCSourceFile(.{ .file = b.path("src/scene_outputs.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    glass_tests.root_module.addCSourceFile(.{ .file = b.path("src/ribbon.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    support.addSceneNodes(glass_tests.root_module);
    // Adaptive contrast's association and damage, through collect and the effect decisions.
    glass_tests.root_module.addCSourceFiles(.{ .files = &.{ "src/scene_output_collect.c", "src/scene_output_effects.c", "src/scene_output_contrast.c" }, .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    const run_glass_tests = b.addRunArtifact(glass_tests);
    run_glass_tests.setEnvironmentVariable("WLR_RENDERER", "gles2");
    b.step("test-glass", "Test the glass registry and its geometry in the graph (no GPU)").dependOn(&run_glass_tests.step);
    // Stage 1 spike of docs/plans/scene-graph.md: the owned pass's primitives, pixel-tested.
    const pass_spike_tests = b.addExecutable(.{
        .name = "pass-spike-tests",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    pass_spike_tests.root_module.addCSourceFile(.{ .file = b.path("src/pass_spike_test.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra" } });
    inline for (.{ "wlroots-0.20", "wayland-server", "pixman-1", "egl", "glesv2" }) |lib| {
        pass_spike_tests.root_module.linkSystemLibrary(lib, .{});
    }
    const run_pass_spike_tests = b.addRunArtifact(pass_spike_tests);
    run_pass_spike_tests.setEnvironmentVariable("WLR_RENDERER", "gles2");
    b.step("test-pass-spike", "Run the owned-pass spike's pixel gates on a headless GLES2 renderer").dependOn(&run_pass_spike_tests.step);
    addScenePassTests(ctx, test_step, backend);
    const run_glass_damage_tests = b.addRunArtifact(glass_tests);
    b.step("test-glass-damage", "Same as test-glass (kept for scripts)").dependOn(&run_glass_damage_tests.step);
    test_step.dependOn(&run_glass_damage_tests.step);
}

fn addScenePassTests(ctx: Context, test_step: *std.Build.Step, backend: @import("context.zig").CompositorTests) void {
    const b = ctx.b;
    const completion_tests = b.addExecutable(.{
        .name = "scene-completion-tests",
        .root_module = b.createModule(.{ .target = ctx.target, .optimize = ctx.optimize, .link_libc = true }),
    });
    completion_tests.root_module.addCSourceFile(.{ .file = b.path("tests/scene_completion.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-UNDEBUG" } });
    const run_completion = b.addRunArtifact(completion_tests);
    b.step("test-scene-completion", "Test GLES output publication and failed pass retirement without a GPU").dependOn(&run_completion.step);
    test_step.dependOn(&run_completion.step);
    const scene_pass_tests = b.addExecutable(.{
        .name = "scene-pass-tests",
        .root_module = b.createModule(.{ .target = ctx.target, .optimize = ctx.optimize, .link_libc = true }),
    });
    support.addRenderDevice(scene_pass_tests.root_module);
    support.addVulkan(scene_pass_tests.root_module, backend.vulkan);
    // The pass fixture includes the drawing backend directly. Link only the
    // additional production scene layers, not another copy of the pass.
    scene_pass_tests.root_module.addCSourceFiles(.{ .files = &support.projection_sources, .flags = &.{ "-std=c11", "-Wall", "-Wextra" } });
    support.addSceneNodes(scene_pass_tests.root_module);
    scene_pass_tests.root_module.addCSourceFiles(.{ .files = &.{ "src/scene_outputs.c", "src/scene_damage.c", "src/scene_output_collect.c", "src/scene_output_effects.c", "src/scene_output_contrast.c", "src/scene_output_draw.c", "src/scene_output_ribbon.c", "src/ribbon.c", "src/glass.c" }, .flags = &.{ "-std=c11", "-Wall", "-Wextra" } });
    scene_pass_tests.root_module.addIncludePath(backend.shader_headers);
    scene_pass_tests.root_module.addCSourceFile(.{ .file = b.path("src/scene_pass_test.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    inline for (.{ "wlroots-0.20", "wayland-server", "pixman-1", "egl", "glesv2" }) |lib| {
        scene_pass_tests.root_module.linkSystemLibrary(lib, .{});
    }
    b.step("build-scene-pass-tests", "Compile the physical-GPU scene pass fixtures").dependOn(&scene_pass_tests.step);
    const run_scene_pass_tests = b.addRunArtifact(scene_pass_tests);
    run_scene_pass_tests.setEnvironmentVariable("WLR_RENDERER", "gles2");
    const run_owned = b.addRunArtifact(scene_pass_tests);
    run_owned.addArg("--owned-gles");
    b.step("test-owned-gles", "Compare the RediWM GLES renderer with wlroots GLES on the same device").dependOn(&run_owned.step);
    for ([_]bool{ false, true }) |vulkan| {
        if (vulkan and !backend.vulkan) continue;
        const lifetime = b.addRunArtifact(scene_pass_tests);
        lifetime.addArg(if (vulkan) "--owned-vulkan-lifetime" else "--owned-lifetime");
        lifetime.setEnvironmentVariable("DBUS_SESSION_BUS_ADDRESS", "unix:path=/nonexistent-rediwm-test-session-bus");
        lifetime.setEnvironmentVariable("DBUS_SYSTEM_BUS_ADDRESS", "unix:path=/nonexistent-rediwm-test-system-bus");
        if (b.graph.environ_map.get("WLR_RENDER_DRM_DEVICE")) |device| lifetime.setEnvironmentVariable("WLR_RENDER_DRM_DEVICE", device);
        if (b.graph.environ_map.get("REDIWM_TEST_LSAN")) |library| lifetime.setEnvironmentVariable("LD_PRELOAD", library);
        b.step(if (vulkan) "test-owned-vulkan-lifetime" else "test-owned-gles-lifetime", "Exercise independent renderer lifetimes without a reference renderer").dependOn(&lifetime.step);
    }
    const run_hdr_tests = b.addRunArtifact(scene_pass_tests);
    run_hdr_tests.addArg("--hdr");
    run_hdr_tests.setEnvironmentVariable("WLR_RENDERER", "gles2");
    if (b.graph.environ_map.get("WLR_RENDER_DRM_DEVICE")) |device| {
        run_scene_pass_tests.setEnvironmentVariable("WLR_RENDER_DRM_DEVICE", device);
        run_owned.setEnvironmentVariable("WLR_RENDER_DRM_DEVICE", device);
        run_hdr_tests.setEnvironmentVariable("WLR_RENDER_DRM_DEVICE", device);
    }
    if (backend.vulkan) {
        const owned_vk = b.addRunArtifact(scene_pass_tests);
        owned_vk.addArg("--owned-vulkan");
        if (b.graph.environ_map.get("WLR_RENDER_DRM_DEVICE")) |device| owned_vk.setEnvironmentVariable("WLR_RENDER_DRM_DEVICE", device);
        b.step("test-owned-vulkan", "Check RediWM Vulkan uploads, DMA-BUFs, drawing, readback and retirement").dependOn(&owned_vk.step);
        const run_vk = b.addRunArtifact(scene_pass_tests);
        run_vk.addArg("--vulkan");
        run_vk.setEnvironmentVariable("WLR_RENDERER", "vulkan");
        if (b.graph.environ_map.get("WLR_RENDER_DRM_DEVICE")) |device| run_vk.setEnvironmentVariable("WLR_RENDER_DRM_DEVICE", device);
        b.step("test-vulkan", "Check Vulkan scene pixels, effects, color and synchronization").dependOn(&run_vk.step);
    }
    b.step("test-hdr", "Check client color, HDR10 encoding and YCbCr pixels on a headless GPU").dependOn(&run_hdr_tests.step);
    b.step("test-scene-pass", "Compare the owned GLES2 pass with wlroots on a headless renderer").dependOn(&run_scene_pass_tests.step);
}
