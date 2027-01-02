//! Assemble the native backend objects and the production Zig desktop.
const std = @import("std");
const support = @import("support.zig");

pub const Renderer = enum { pixman, gles, vulkan };

pub fn add(ctx: @import("context.zig").Context, module: *std.Build.Module, renderer: Renderer, kms: bool, xwayland: bool, recorder: bool, use_llvm: bool, sysconfdir: []const u8) *std.Build.Step.Compile {
    const b = ctx.b;
    const auth = b.option(bool, "native-auth", "Enable local PAM unlock for the native desktop") orelse false;
    const options = b.addOptions();
    options.addOption(bool, "test_waits", b.option(bool, "native-test-waits", "Enable private window wait qualification with [ipc] automation") orelse false);
    options.addOption(bool, "test_capture", b.option(bool, "native-test-capture", "Enable screenshot IPC only in a private simulated KMS fixture") orelse false);
    options.addOption(bool, "test_input", b.option(bool, "native-test-input", "Enable input actions only in a private simulated KMS fixture") orelse false);
    options.addOption(bool, "auth", auth);
    if (auth) support.addSessionAuth(b, module, sysconfdir);
    options.addOption(bool, "kms", kms);
    options.addOption([]const u8, "renderer_name", @tagName(renderer));
    options.addOption(bool, "vulkan", renderer == .vulkan);
    const sibling = b.option(bool, "native-vulkan-sibling", "Build the supervised physical Vulkan sibling") orelse false;
    if (sibling and (renderer != .vulkan or !kms)) @panic("native-vulkan-sibling requires -Dnative-desktop=vulkan -Dnative-kms=true");
    options.addOption(bool, "vulkan_sibling", sibling);
    options.addOption(bool, "xwayland", xwayland);
    options.addOption(bool, "recorder", recorder);
    module.addOptions("native_options", options);
    const host = b.graph.host.result;
    const target = module.resolved_target.?;
    const make = if (host.os.tag == .freebsd) "gmake" else "make";
    const archive = b.addSystemCommand(&.{ make, "-C" });
    archive.addDirectoryArg(b.path("src/native"));
    archive.addFileInput(b.path("src/native/desktop.h"));
    archive.addFileInput(b.path("src/native/direct_input.h"));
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
        "ribbon.h",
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
    archive.addFileInput(b.path("protocol/wlr-virtual-pointer-unstable-v1.xml"));
    archive.addFileInput(b.path("protocol/wlr-output-management-unstable-v1.xml"));
    archive.addFileInput(b.path("protocol/wlr-foreign-toplevel-management-unstable-v1.xml"));
    archive.addFileInput(b.path("protocol/server-decoration.xml"));
    archive.addFileInput(b.path("protocol/rediwm-titlebar-tabs-v1.xml"));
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
    const native_scene = b.createModule(.{ .root_source_file = scene.getOutput() });
    module.addImport("native_scene", native_scene);
    const geometry_abi = b.createModule(.{ .root_source_file = b.path("src/native_model_geometry.zig"), .target = target, .optimize = module.optimize.? });
    geometry_abi.addImport("native_scene", native_scene);
    geometry_abi.addImport("desktop_model", ctx.desktop_model);
    const geometry_abi_run = b.addRunArtifact(b.addTest(.{ .root_module = geometry_abi }));
    b.step("test-desktop-model-native", "Test neutral geometry conversions against native C ABI").dependOn(&geometry_abi_run.step);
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
    module.addCSourceFile(.{ .file = b.path("src/polkit/native.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    module.linkSystemLibrary("pthread", .{});
    module.addCSourceFile(.{ .file = b.path("src/secret_service/supervisor_spawn.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    const secret_worker = b.addExecutable(.{
        .name = "rediwm-secret-service",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/secret_worker_main.zig"),
            .target = target,
            .optimize = module.optimize.?,
            .link_libc = true,
        }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    secret_worker.root_module.addImport("platform", ctx.platform_mod);
    secret_worker.root_module.addImport("dbus", ctx.dbus_mod);
    secret_worker.root_module.addImport("wayland", ctx.wayland);
    secret_worker.root_module.linkSystemLibrary("wayland-server", .{});
    secret_worker.root_module.linkSystemLibrary("sodium", .{});
    secret_worker.root_module.linkSystemLibrary("crypto", .{});
    secret_worker.root_module.addCSourceFile(.{ .file = b.path("src/secret_service/session_handshake.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    secret_worker.root_module.addCSourceFile(.{ .file = b.path("src/secret_service/session_cipher.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    secret_worker.root_module.addCSourceFile(.{ .file = b.path("src/secret_service/login_relay.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    const install_secret_worker = b.addInstallArtifact(secret_worker, .{});
    b.getInstallStep().dependOn(&install_secret_worker.step);
    b.step("rediwm-secret-service", "Build and stage the Secret Service worker").dependOn(&install_secret_worker.step);
    inline for (.{ "wayland-server", "wayland-client", "pixman-1", "cairo", "freetype2", "harfbuzz", "fontconfig", "xkbcommon", "m" }) |lib| module.linkSystemLibrary(lib, .{});
    addDesktopTests(b, module, ctx.desktop_model, &geometry_abi_run.step);
    const strict_dwt_tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/input/strict_dwt.zig"), .target = target, .optimize = module.optimize.? }) });
    b.step("test-native-strict-dwt", "Test strict physical touchpad event filtering and sequence lifetimes").dependOn(&b.addRunArtifact(strict_dwt_tests).step);
    addSettingsPortalTest(b, module, use_llvm);
    // Requires a separate installed recorder and private Wayland connection.
    const real_recording_tests = b.addTest(.{ .root_module = module, .filters = &.{"native recording real private protocol"} });
    const run_real_recording_tests = b.addRunArtifact(real_recording_tests);
    b.step("test-native-recording-real", "Exercise the actual installed recorder over a private Wayland connection").dependOn(&run_real_recording_tests.step);
    if (auth) addLockTest(b, module, use_llvm);
    const desktop = b.addExecutable(.{
        .name = if (sibling) "rediwm-native-desktop-vulkan" else "rediwm-native-desktop",
        .root_module = module,
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    if (sibling) {
        // Install just this binary into the existing GLES prefix. Do not
        // replace the supervisor, helpers, or the default executable.
        b.step("native-vulkan-sibling", "Install only the Vulkan compositor sibling").dependOn(&b.addInstallArtifact(desktop, .{}).step);
    } else b.installArtifact(desktop);
    return desktop;
}

/// Focused steps build just their own selection. The CI suite compiles the
/// union once, so overlapping filters run the same test only once.
fn addDesktopTests(b: *std.Build, module: *std.Build.Module, desktop_model: *std.Build.Module, geometry_abi: *std.Build.Step) void {
    const Group = struct {
        name: []const u8,
        description: []const u8,
        filters: []const []const u8,
    };
    const groups = [_]Group{
        .{ .name = "test-native-taskbar-raster", .description = "Compare bounded native taskbar raster against the full paint", .filters = &.{"native taskbar raster"} },
        .{ .name = "test-native-desktop-properties", .description = "Exercise native Desktop Properties worker and event-loop ownership", .filters = &.{"native Desktop Properties"} },
        .{ .name = "test-native-start-view", .description = "Exercise the shared Start view on the native host", .filters = &.{"native Start view"} },
        .{ .name = "test-native-notification-model", .description = "Exercise notification history and lifetime on the native host", .filters = &.{"native notification model"} },
        .{ .name = "test-native-notification-center", .description = "Paint and operate the native notification center", .filters = &.{"native notification center"} },
        .{ .name = "test-native-power-actions", .description = "Exercise native session power authorization gates", .filters = &.{"native power actions"} },
        .{ .name = "test-native-power-menu", .description = "Paint and exercise the shared power card menu", .filters = &.{"native power menu"} },
        .{ .name = "test-native-emoji", .description = "Paint and operate the shared native emoji view", .filters = &.{"native emoji view"} },
        .{ .name = "test-native-calendar", .description = "Paint and exercise the shared calendar", .filters = &.{ "native calendar", "calendar leap", "calendar dates", "calendar controls" } },
        .{ .name = "test-native-audio-service", .description = "Exercise native audio service policy and confirmed device availability", .filters = &.{ "native audio service", "snapshot owns device", "mixer topology" } },
        .{ .name = "test-native-volume", .description = "Exercise shared production mixer widgets", .filters = &.{"native volume view"} },
        .{ .name = "test-native-brightness", .description = "Exercise shared brightness request and native authorization policy", .filters = &.{ "native brightness", "brightness result", "backlight steps" } },
        .{ .name = "test-native-osd", .description = "Exercise native confirmed hardware feedback and idle deadlines", .filters = &.{"native OSD"} },
        .{ .name = "test-native-media", .description = "Exercise native media service routing and private bus policy", .filters = &.{"native media service"} },
        .{ .name = "test-native-settings", .description = "Exercise retained native Settings and service guards", .filters = &.{"native settings"} },
        .{ .name = "test-native-settings-portal", .description = "Exercise native Settings portal session authority and live scheme", .filters = &.{"native settings portal"} },
        .{ .name = "test-native-capture-clipboard", .description = "Exercise capture clipboard grant retirement", .filters = &.{"native capture clipboard"} },
        .{ .name = "test-native-screenshot-worker", .description = "Exercise shared screenshot worker publication and callback lifetime", .filters = &.{"native screenshot worker"} },
        .{ .name = "test-native-screenshot-picker", .description = "Exercise native screenshot selection geometry and stable window tokens", .filters = &.{"native screenshot picker"} },
        .{ .name = "test-native-screenshot-preference", .description = "Exercise atomic native screenshot setting and readback", .filters = &.{"native screenshot preference"} },
        .{ .name = "test-native-capture-receipt", .description = "Exercise native capture history and taskbar geometry", .filters = &.{ "native capture receipt", "only the latest actual publication" } },
        .{ .name = "test-native-capture-tooltip", .description = "Exercise delayed noninteractive native capture tooltips", .filters = &.{"native capture tooltip"} },
        .{ .name = "test-native-capture-multihead", .description = "Exercise secondary-output picker geometry", .filters = &.{"native capture multihead"} },
        .{ .name = "test-native-recording-receipt", .description = "Exercise bounded recorder publication receipt", .filters = &.{"recording receipt"} },
        .{ .name = "test-native-recording-manager", .description = "Exercise private recording connection, child receipt and stale preparation", .filters = &.{"native recording manager"} },
        .{ .name = "test-native-recording-controls", .description = "Exercise recording picker and taskbar controls", .filters = &.{ "native recording controls", "native recording picker" } },
        .{ .name = "test-native-refresh-rate", .description = "Exercise when a display switches its refresh rate, and what a refusal ends", .filters = &.{"native refresh rate"} },
        .{ .name = "test-native-battery", .description = "Exercise native power-supply snapshots and taskbar state", .filters = &.{"native battery"} },
        .{ .name = "test-native-network-host", .description = "Exercise shared NetworkManager host and private protocol", .filters = &.{"native network host"} },
        .{ .name = "test-native-network-view", .description = "Exercise retained native Wi-Fi and Ethernet controls", .filters = &.{"native network view"} },
        .{ .name = "test-native-power-profiles", .description = "Exercise power profile wire protocol and host boundary", .filters = &.{ "native power profile host", "native power mode", "profiles round-trip", "cycling wraps", "properties parse the active profile" } },
        .{ .name = "test-native-keyboard-group", .description = "Exercise actual XKB group switching and modifier retention", .filters = &.{"native keyboard group"} },
        .{ .name = "test-native-input-sources", .description = "Exercise shared source labels and actual keymap observation", .filters = &.{"native input source model"} },
        .{ .name = "test-native-tray-service", .description = "Exercise the shared StatusNotifier and D-Bus menu protocol", .filters = &.{ "native tray service", "native app tray", "SNI " } },
        .{ .name = "test-native-pointer-preferences", .description = "Test native scalar pointer defaults and checked async persistence", .filters = &.{"native pointer preference"} },
        .{ .name = "test-native-autostart", .description = "Exercise verified native session autostart and shared launcher policy", .filters = &.{ "native autostart", "native shortcut launch" } },
        .{ .name = "test-native-shortcuts", .description = "Exercise configured native compositor shortcut policy", .filters = &.{ "native shortcut mapping", "native shortcut launch", "shared shortcut route" } },
        .{ .name = "test-native-switcher", .description = "Exercise native MRU switcher card raster and shared linear layout", .filters = &.{ "native visual switcher", "linear switcher viewport" } },
        .{ .name = "test-native-chip-preview", .description = "Exercise the taskbar's live window previews: hover policy, placement and clicks", .filters = &.{ "native chip preview", "cold hover and repeated motion", "changing target restarts", "warm grace", "an expired request", "replacement output", "timer failure drops" } },
        .{ .name = "test-native-window-rules", .description = "Exercise shared native Wayland live window-rule resolution", .filters = &.{"native window rules"} },
        .{ .name = "test-native-ipc-read", .description = "Check desktop IPC envelopes and native scene snapshots without a socket", .filters = &.{"native read IPC"} },
        .{ .name = "test-native-settings-ipc", .description = "Exercise Clint's IPC transport, output plans and pointer rollback for rediwm-settings", .filters = &.{ "native settings IPC", "native output change", "display tools change", "native config preview", "native held keys", "native console keys", "native KMS refusals", "native KMS last display", "a refused pointer change" } },
        .{ .name = "test-native-snap-model", .description = "Exercise shared window geometry and keyboard transitions", .filters = &.{"shared snap model"} },
        .{ .name = "test-native-shell-ime", .description = "Exercise native shell text-field composition and lifetime", .filters = &.{"native shell IME"} },
        .{ .name = "test-native-transfer-subscriber", .description = "Exercise shared Files subscription over a private stream", .filters = &.{ "native transfer subscriber", "native transfer panel" } },
        .{ .name = "test-native-menu-slide", .description = "Compare the taskbar menus' placement, tails and slide with Classic's", .filters = &.{"native menu slide"} },
        .{ .name = "test-native-window-menu", .description = "Check the window menu's body with and without a blurred backdrop", .filters = &.{"native window menu"} },
        .{ .name = "test-native-move-glow", .description = "Exercise native move perimeter geometry and fade", .filters = &.{"native move perimeter"} },
        .{ .name = "test-native-workspaces", .description = "Exercise native workspace indicator and selector", .filters = &.{ "native workspace selector", "native workspace layout controls" } },
    };
    var filters: std.ArrayList([]const u8) = .empty;
    for (groups) |group| {
        const tests = b.addTest(.{ .root_module = module, .filters = group.filters });
        b.step(group.name, group.description).dependOn(&b.addRunArtifact(tests).step);
        filters.appendSlice(b.allocator, group.filters) catch @panic("OOM");
    }
    const suite = b.addTest(.{ .root_module = module, .filters = filters.items });
    const native_suite = b.step("test-native-suite", "Run the native desktop unit tests together");
    native_suite.dependOn(&b.addRunArtifact(suite).step);
    native_suite.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = desktop_model })).step);
    native_suite.dependOn(geometry_abi);
}

fn addSettingsPortalTest(b: *std.Build, module: *std.Build.Module, use_llvm: bool) void {
    const fixture = b.addExecutable(.{
        .name = "native-settings-portal-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/native_settings_portal_fixture.zig"),
            .target = module.resolved_target.?,
            .optimize = module.optimize.?,
            .link_libc = true,
        }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    fixture.root_module.addImport("desktop", module);
    const run = b.addSystemCommand(&.{"python3"});
    run.addFileArg(b.path("tests/native_settings_portal.py"));
    run.addArtifactArg(fixture);
    b.step("test-native-settings-portal-bus", "Exercise native appearance portal over a fresh private D-Bus daemon").dependOn(&run.step);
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
