//! Assemble the native backend objects and the production Zig desktop.
const std = @import("std");
const support = @import("support.zig");

pub const Renderer = enum { pixman, gles, vulkan };

pub fn add(ctx: @import("context.zig").Context, module: *std.Build.Module, renderer: Renderer, kms: bool, xwayland: bool, recorder: bool, use_llvm: bool, sysconfdir: []const u8) void {
    const b = ctx.b;
    const auth = b.option(bool, "native-auth", "Enable local PAM unlock for the native desktop") orelse false;
    const options = b.addOptions();
    options.addOption(bool, "auth", auth);
    if (auth) support.addSessionAuth(b, module, sysconfdir);
    options.addOption(bool, "kms", kms);
    options.addOption(bool, "xwayland", xwayland);
    options.addOption(bool, "recorder", recorder);
    module.addOptions("native_options", options);
    const host = b.graph.host.result;
    const target = module.resolved_target.?;
    const make = if (host.os.tag == .freebsd) "gmake" else "make";
    const archive = b.addSystemCommand(&.{ make, "-C" });
    archive.addDirectoryArg(b.path("src/native"));
    archive.addFileInput(b.path("src/native/desktop.h"));
    // Keep the C flags in the archive cache key and emit machine code even
    // if the host package builder enables GCC link-time optimization.
    const flags = b.graph.environ_map.get("CFLAGS") orelse "";
    // Make does not inherit Zig's optimization mode. Put explicit package
    // flags last so distributors can still override the default.
    const optimization = switch (module.optimize.?) {
        .Debug => "",
        .ReleaseSafe => "-O2",
        .ReleaseFast => "-O3",
        .ReleaseSmall => "-Os",
    };
    archive.addArg(b.fmt("CFLAGS={s} {s} -fno-lto", .{ optimization, flags }));
    // An external make otherwise compiles the archive for the build host.
    if (target.result.os.tag != host.os.tag or target.result.cpu.arch != host.cpu.arch) {
        const triple = target.query.zigTriple(b.allocator) catch @panic("OOM");
        archive.addArg(b.fmt("CC=zig cc -target {s}", .{triple}));
    }
    archive.addArgs(&.{ "archive", b.fmt("renderer={s}", .{@tagName(renderer)}) });
    const objects = archive.addOutputDirectoryArg2("native", .{ .prefix = "out=", .make_absolute = true });
    for ([_][]const u8{
        "native/color.h",
        "native/output.h",
        "native/Makefile",
        "native/server.h",
        "native/capture.h",
        "native/bindings.h",
        "native/activation.h",
        "native/cursor.h",
        "native/touch.h",
        "native/pointer.h",
        "surface_transform.h",
        "native/seat_internal.h",
        "native/seat.h",
        "node.c",
        "node_core.h",
        "node_attachment.h",
        "scene_graph.h",
        "scene_sector.h",
        "surface_layout.h",
    }) |name| archive.addFileInput(b.path(b.fmt("src/{s}", .{name})));
    archive.addFileInput(b.path("src/native/protocols.h"));
    archive.addFileInput(b.path("src/native/layer.h"));
    archive.addFileInput(b.path("src/native/popup.h"));
    archive.addFileInput(b.path("src/native/window.h"));
    archive.addFileInput(b.path("src/native/lock.h"));
    archive.addFileInput(b.path("src/native/drag.h"));
    archive.addFileInput(b.path("src/native/clipboard.h"));
    archive.addFileInput(b.path("src/native/text_input.h"));
    archive.addFileInput(b.path("protocol/wlr-layer-shell-unstable-v1.xml"));
    if (renderer != .pixman) {
        archive.addFileInput(b.path("src/scene_quad.h"));
        archive.addFileInput(b.path("tools/scene_shaders.py"));
        archive.addDirectoryArg2(b.path("src/shaders"), .{ .prefix = "shader_dir=", .make_absolute = true });
    }
    if (renderer == .vulkan) {
        archive.addFileInput(b.path("src/vk/pipeline_build.h"));
        archive.addFileInput(b.path("src/vk/dma_layout.h"));
        archive.addFileInput(b.path("src/native/vulkan.h"));
        module.linkSystemLibrary("vulkan", .{});
    }
    if (renderer != .pixman) {
        for ([_][]const u8{
            "native/dmabuf.h",        "native/sync.h",
            "platform/dmabuf_sync.h",
        }) |name| archive.addFileInput(b.path(b.fmt("src/{s}", .{name})));
        inline for (.{ "libdrm", "gbm" }) |lib| module.linkSystemLibrary(lib, .{});
    }
    if (renderer == .gles) {
        for ([_][]const u8{
            "native/gles.h", "scene_dma_image.h", "scene_program_build.h", "scene_pass_uniform.h",
        }) |name| archive.addFileInput(b.path(b.fmt("src/{s}", .{name})));
        inline for (.{ "egl", "glesv2" }) |lib| module.linkSystemLibrary(lib, .{});
    }
    if (xwayland) {
        archive.addArg("xwayland=1");
        module.addImport("c_xserver", support.cHeader(b, target, module.optimize.?, b.path("src/native/xserver.h"), &.{"xau"}));
        module.linkSystemLibrary("xau", .{});
        archive.addFileInput(b.path("src/native/xselection.h"));
        module.linkSystemLibrary("xcb-xfixes", .{});
        module.linkSystemLibrary("xcb", .{});
        module.linkSystemLibrary("xcb-composite", .{});
    }
    if (kms) {
        module.addImport("c_libinput", support.cHeader(b, target, module.optimize.?, b.path("src/c/libinput.h"), &.{ "libinput", "libudev" }));
        if (renderer == .pixman) module.linkSystemLibrary("drm", .{});
        inline for (.{ "libseat", "libinput", "libudev" }) |lib| module.linkSystemLibrary(lib, .{});
    }
    module.addObjectFile(objects.path(b, "librediwm-native.a"));
    const scene = support.cTranslation(b, target, module.optimize.?, b.path("src/native/bindings.h"), &.{ "wayland-client", "wayland-server", "pixman-1" });
    scene.addIncludePath(objects);
    if (xwayland) {
        scene.defineCMacro("REDIWM_NATIVE_XWAYLAND", "1");
        inline for (.{ "xcb", "xcb-composite", "xcb-xfixes" }) |lib| scene.linkSystemLibrary(lib, .{});
    }
    if (kms) {
        scene.defineCMacro("REDIWM_NATIVE_KMS", "1");
        inline for (.{ "libdrm", "libinput", "libseat", "libudev", "xkbcommon" }) |lib| scene.linkSystemLibrary(lib, .{});
    }
    if (renderer != .pixman) {
        scene.defineCMacro("REDIWM_NATIVE_GPU", "1");
        scene.defineCMacro(if (renderer == .gles) "REDIWM_NATIVE_GLES" else "REDIWM_NATIVE_VULKAN", "1");
        inline for (.{ "libdrm", "gbm" }) |lib| scene.linkSystemLibrary(lib, .{});
        if (renderer == .gles) inline for (.{ "egl", "glesv2" }) |lib| scene.linkSystemLibrary(lib, .{});
        if (renderer == .vulkan) scene.linkSystemLibrary("vulkan", .{});
    }
    module.addImport("native_scene", b.createModule(.{ .root_source_file = scene.getOutput() }));
    module.addImport("c_native", support.cHeader(b, module.resolved_target.?, module.optimize.?, b.path("src/native/desktop.h"), &.{}));
    // Linux foreign wallpapers decode in the separately installed sandboxed image worker.
    // The native screenshot worker still encodes compositor-owned pixels with libpng.
    if (target.result.os.tag == .linux) {
        module.linkSystemLibrary("libpng16", .{});
    } else {
        support.addWallpaperCodec(b, module);
    }
    module.addImport("c_pulse", ctx.c.pulse);
    module.linkSystemLibrary("libpulse", .{});
    support.addBass(b, module);
    support.addBassDsp(b, target);
    support.addVolumes(b, module, ctx.dbus_mod, ctx.wayland, ctx.platform_mod);
    inline for (.{ "wayland-server", "wayland-client", "pixman-1", "cairo", "freetype2", "harfbuzz", "fontconfig", "xkbcommon", "m" }) |lib| module.linkSystemLibrary(lib, .{});
    const native_taskbar_raster_tests = b.addTest(.{ .root_module = module, .filters = &.{"native taskbar raster"} });
    const run_native_taskbar_raster_tests = b.addRunArtifact(native_taskbar_raster_tests);
    b.step("test-native-taskbar-raster", "Compare bounded native taskbar raster against the full paint").dependOn(&run_native_taskbar_raster_tests.step);
    const properties_tests = b.addTest(.{ .root_module = module, .filters = &.{"native Desktop Properties"} });
    b.step("test-native-desktop-properties", "Exercise native Desktop Properties worker and event-loop ownership").dependOn(&b.addRunArtifact(properties_tests).step);
    const native_start_tests = b.addTest(.{ .root_module = module, .filters = &.{"native Start view"} });
    const run_native_start_tests = b.addRunArtifact(native_start_tests);
    b.step("test-native-start-view", "Exercise the shared Start view on the native host").dependOn(&run_native_start_tests.step);
    const notification_tests = b.addTest(.{ .root_module = module, .filters = &.{"native notification model"} });
    const run_notification_tests = b.addRunArtifact(notification_tests);
    b.step("test-native-notification-model", "Exercise notification history and lifetime on the native host").dependOn(&run_notification_tests.step);
    const center_tests = b.addTest(.{ .root_module = module, .filters = &.{"native notification center"} });
    const run_center_tests = b.addRunArtifact(center_tests);
    b.step("test-native-notification-center", "Paint and operate the native notification center").dependOn(&run_center_tests.step);
    const power_tests = b.addTest(.{ .root_module = module, .filters = &.{"native power actions"} });
    const run_power_tests = b.addRunArtifact(power_tests);
    b.step("test-native-power-actions", "Exercise native session power authorization gates").dependOn(&run_power_tests.step);
    const power_menu_tests = b.addTest(.{ .root_module = module, .filters = &.{"native power menu"} });
    const run_power_menu_tests = b.addRunArtifact(power_menu_tests);
    b.step("test-native-power-menu", "Paint and exercise the shared power card menu").dependOn(&run_power_menu_tests.step);
    const emoji_tests = b.addTest(.{ .root_module = module, .filters = &.{"native emoji view"} });
    const run_emoji_tests = b.addRunArtifact(emoji_tests);
    b.step("test-native-emoji", "Paint and operate the shared native emoji view").dependOn(&run_emoji_tests.step);
    const calendar_tests = b.addTest(.{ .root_module = module, .filters = &.{ "native calendar", "calendar leap", "calendar dates", "calendar controls" } });
    const run_calendar_tests = b.addRunArtifact(calendar_tests);
    b.step("test-native-calendar", "Paint and exercise the shared calendar").dependOn(&run_calendar_tests.step);
    const audio_tests = b.addTest(.{ .root_module = module, .filters = &.{ "native audio service", "snapshot owns device", "mixer topology" } });
    const run_audio_tests = b.addRunArtifact(audio_tests);
    b.step("test-native-audio-service", "Exercise native audio service policy and confirmed device availability").dependOn(&run_audio_tests.step);
    const mixer_tests = b.addTest(.{ .root_module = module, .filters = &.{"native volume view"} });
    const run_mixer_tests = b.addRunArtifact(mixer_tests);
    b.step("test-native-volume", "Exercise shared production mixer widgets").dependOn(&run_mixer_tests.step);
    const brightness_tests = b.addTest(.{ .root_module = module, .filters = &.{ "native brightness", "brightness result", "backlight steps" } });
    const run_brightness_tests = b.addRunArtifact(brightness_tests);
    b.step("test-native-brightness", "Exercise shared brightness request and native authorization policy").dependOn(&run_brightness_tests.step);
    const osd_tests = b.addTest(.{ .root_module = module, .filters = &.{"native OSD"} });
    const run_osd_tests = b.addRunArtifact(osd_tests);
    b.step("test-native-osd", "Exercise native confirmed hardware feedback and idle deadlines").dependOn(&run_osd_tests.step);
    const media_tests = b.addTest(.{ .root_module = module, .filters = &.{"native media service"} });
    const run_media_tests = b.addRunArtifact(media_tests);
    b.step("test-native-media", "Exercise native media service routing and private bus policy").dependOn(&run_media_tests.step);
    const settings_tests = b.addTest(.{ .root_module = module, .filters = &.{"native settings"} });
    const run_settings_tests = b.addRunArtifact(settings_tests);
    b.step("test-native-settings", "Exercise retained native Settings and service guards").dependOn(&run_settings_tests.step);
    const capture_grant_tests = b.addTest(.{ .root_module = module, .filters = &.{"native capture clipboard"} });
    const run_capture_grant_tests = b.addRunArtifact(capture_grant_tests);
    b.step("test-native-capture-clipboard", "Exercise capture clipboard grant retirement").dependOn(&run_capture_grant_tests.step);
    const capture_worker_tests = b.addTest(.{ .root_module = module, .filters = &.{"native screenshot worker"} });
    const run_capture_worker_tests = b.addRunArtifact(capture_worker_tests);
    b.step("test-native-screenshot-worker", "Exercise shared screenshot worker publication and callback lifetime").dependOn(&run_capture_worker_tests.step);
    const picker_tests = b.addTest(.{ .root_module = module, .filters = &.{"native screenshot picker"} });
    const run_picker_tests = b.addRunArtifact(picker_tests);
    b.step("test-native-screenshot-picker", "Exercise native screenshot selection geometry and stable window tokens").dependOn(&run_picker_tests.step);
    const preference_tests = b.addTest(.{ .root_module = module, .filters = &.{"native screenshot preference"} });
    const run_preference_tests = b.addRunArtifact(preference_tests);
    b.step("test-native-screenshot-preference", "Exercise atomic native screenshot setting and readback").dependOn(&run_preference_tests.step);
    const receipt_tests = b.addTest(.{ .root_module = module, .filters = &.{ "native capture receipt", "only the latest actual publication" } });
    const run_receipt_tests = b.addRunArtifact(receipt_tests);
    b.step("test-native-capture-receipt", "Exercise native capture history and taskbar geometry").dependOn(&run_receipt_tests.step);
    const tip_tests = b.addTest(.{ .root_module = module, .filters = &.{"native capture tooltip"} });
    const run_tip_tests = b.addRunArtifact(tip_tests);
    b.step("test-native-capture-tooltip", "Exercise delayed noninteractive native capture tooltips").dependOn(&run_tip_tests.step);
    const multihead_capture_tests = b.addTest(.{ .root_module = module, .filters = &.{"native capture multihead"} });
    const run_multihead_capture_tests = b.addRunArtifact(multihead_capture_tests);
    b.step("test-native-capture-multihead", "Exercise secondary-output picker geometry").dependOn(&run_multihead_capture_tests.step);
    const recording_receipt_tests = b.addTest(.{ .root_module = module, .filters = &.{"recording receipt"} });
    const run_recording_receipt_tests = b.addRunArtifact(recording_receipt_tests);
    b.step("test-native-recording-receipt", "Exercise bounded recorder publication receipt").dependOn(&run_recording_receipt_tests.step);
    const recording_manager_tests = b.addTest(.{ .root_module = module, .filters = &.{"native recording manager"} });
    const run_recording_manager_tests = b.addRunArtifact(recording_manager_tests);
    b.step("test-native-recording-manager", "Exercise private recording connection, child receipt and stale preparation").dependOn(&run_recording_manager_tests.step);
    const recording_control_tests = b.addTest(.{ .root_module = module, .filters = &.{ "native recording controls", "native recording picker" } });
    const run_recording_control_tests = b.addRunArtifact(recording_control_tests);
    b.step("test-native-recording-controls", "Exercise recording picker and taskbar controls").dependOn(&run_recording_control_tests.step);
    const real_recording_tests = b.addTest(.{ .root_module = module, .filters = &.{"native recording real private protocol"} });
    const run_real_recording_tests = b.addRunArtifact(real_recording_tests);
    b.step("test-native-recording-real", "Exercise the actual installed recorder over a private Wayland connection").dependOn(&run_real_recording_tests.step);
    const battery_tests = b.addTest(.{ .root_module = module, .filters = &.{"native battery"} });
    const run_battery_tests = b.addRunArtifact(battery_tests);
    b.step("test-native-battery", "Exercise native power-supply snapshots and taskbar state").dependOn(&run_battery_tests.step);
    const network_tests = b.addTest(.{ .root_module = module, .filters = &.{"native network host"} });
    const run_network_tests = b.addRunArtifact(network_tests);
    b.step("test-native-network-host", "Exercise shared NetworkManager host and private protocol").dependOn(&run_network_tests.step);
    const network_view_tests = b.addTest(.{ .root_module = module, .filters = &.{"native network view"} });
    const run_network_view_tests = b.addRunArtifact(network_view_tests);
    b.step("test-native-network-view", "Exercise retained native Wi-Fi and Ethernet controls").dependOn(&run_network_view_tests.step);
    const profile_tests = b.addTest(.{ .root_module = module, .filters = &.{ "native power profile host", "profiles round-trip", "cycling wraps", "properties parse the active profile" } });
    const run_profile_tests = b.addRunArtifact(profile_tests);
    b.step("test-native-power-profiles", "Exercise power profile wire protocol and host boundary").dependOn(&run_profile_tests.step);
    const group_tests = b.addTest(.{ .root_module = module, .filters = &.{"native keyboard group"} });
    const run_group_tests = b.addRunArtifact(group_tests);
    b.step("test-native-keyboard-group", "Exercise actual XKB group switching and modifier retention").dependOn(&run_group_tests.step);
    const source_tests = b.addTest(.{ .root_module = module, .filters = &.{"native input source model"} });
    const run_source_tests = b.addRunArtifact(source_tests);
    b.step("test-native-input-sources", "Exercise shared source labels and actual keymap observation").dependOn(&run_source_tests.step);
    const tray_service_tests = b.addTest(.{ .root_module = module, .filters = &.{ "native tray service", "native app tray", "SNI " } });
    const run_tray_service_tests = b.addRunArtifact(tray_service_tests);
    b.step("test-native-tray-service", "Exercise the shared StatusNotifier and D-Bus menu protocol").dependOn(&run_tray_service_tests.step);
    const strict_dwt_tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/input/strict_dwt.zig"), .target = target, .optimize = module.optimize.? }) });
    b.step("test-native-strict-dwt", "Test strict physical touchpad event filtering and sequence lifetimes").dependOn(&b.addRunArtifact(strict_dwt_tests).step);
    const pointer_preference_tests = b.addTest(.{ .root_module = module, .filters = &.{"native pointer preference"} });
    b.step("test-native-pointer-preferences", "Test native scalar pointer defaults and checked async persistence").dependOn(&b.addRunArtifact(pointer_preference_tests).step);
    const autostart_tests = b.addTest(.{ .root_module = module, .filters = &.{ "native autostart", "native shortcut launch" } });
    b.step("test-native-autostart", "Exercise verified native session autostart and shared launcher policy").dependOn(&b.addRunArtifact(autostart_tests).step);
    const shortcut_tests = b.addTest(.{ .root_module = module, .filters = &.{ "native shortcut mapping", "native shortcut launch" } });
    const run_shortcut_tests = b.addRunArtifact(shortcut_tests);
    b.step("test-native-shortcuts", "Exercise configured native compositor shortcut policy").dependOn(&run_shortcut_tests.step);
    const snap_model_tests = b.addTest(.{ .root_module = module, .filters = &.{"shared snap model"} });
    const run_snap_model_tests = b.addRunArtifact(snap_model_tests);
    b.step("test-native-snap-model", "Exercise shared window geometry and keyboard transitions").dependOn(&run_snap_model_tests.step);
    const shell_ime_tests = b.addTest(.{ .root_module = module, .filters = &.{"native shell IME"} });
    b.step("test-native-shell-ime", "Exercise native shell text-field composition and lifetime").dependOn(&b.addRunArtifact(shell_ime_tests).step);
    const transfer_tests = b.addTest(.{ .root_module = module, .filters = &.{ "native transfer subscriber", "native transfer panel" } });
    b.step("test-native-transfer-subscriber", "Exercise shared Files subscription over a private stream").dependOn(&b.addRunArtifact(transfer_tests).step);
    const workspace_tests = b.addTest(.{ .root_module = module, .filters = &.{ "native workspace selector", "native workspace layout controls" } });
    b.step("test-native-workspaces", "Exercise native workspace indicator and selector").dependOn(&b.addRunArtifact(workspace_tests).step);
    if (auth) addLockTest(b, module, use_llvm);
    b.installArtifact(b.addExecutable(.{
        .name = "rediwm-native-desktop",
        .root_module = module,
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    }));
}

fn addLockTest(b: *std.Build, module: *std.Build.Module, use_llvm: bool) void {
    const fixture = b.addExecutable(.{
        .name = "native-lock-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/native_lock_fixture.zig"),
            .target = module.resolved_target.?,
            .optimize = module.optimize.?,
            .link_libc = true,
        }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    fixture.root_module.addImport("desktop", module);
    fixture.root_module.addCSourceFile(.{
        .file = b.path("tests/auth_test.c"),
        .flags = &.{ "-std=c11", "-UNDEBUG", "-DREDIWM_AUTH_EXTERNAL_WORKER", "-DREDIWM_AUTH_EMBEDDED_TEST" },
    });
    const run = b.addSystemCommand(&.{"python3"});
    run.addFileArg(b.path("tests/native_scene/outer.py"));
    run.addArgs(&.{ "zig-out/native-scene", "--auth", "--desktop" });
    run.addArtifactArg(fixture);
    b.step("test-native-auth", "Exercise native lock recovery with link-time fake PAM").dependOn(&run.step);
}
