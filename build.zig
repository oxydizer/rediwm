//! RediWM's build: options, the shared modules, the compositor and rediwm-msg.
//! The other programs, installed data, the session binaries and every test step
//! are in build/ (apps, data, session, tests.zig); generated Wayland bindings in
//! build/protocols.zig, helpers in build/support.zig.

const std = @import("std");

const Context = @import("build/context.zig").Context;
const protocols = @import("build/protocols.zig");
const apps = @import("build/apps.zig");
const player_build = @import("build/player.zig");
const video_build = @import("build/video.zig");
const qt_style = @import("build/qt_style.zig");
const data = @import("build/data.zig");
const session_build = @import("build/session.zig");
const tests = @import("build/tests.zig");
const support = @import("build/support.zig");
const addBass = support.addBass;
const addBassDsp = support.addBassDsp;
const addGlass = support.addGlass;
const addThumbCodec = support.addThumbCodec;
const addShellUi = support.addShellUi;
const localizedData = support.localizedData;
const addCatalogInputs = support.addCatalogInputs;

/// Themes compiled into `ui` (theme_presets.zig `bundled`).
const embedded_themes = .{ "rediwm-dark", "rediwm-light" };
/// Themes installed as packs in share/rediwm/themes/<id>/theme.toml.
/// chamfer-blue is left out until it is ready.
const installed_themes = .{
    "amber-dawn",
    "amber-dusk",
    "arctic-blue",
    "blackout",
    "candy-arcade",
    "classic-95",
    "gold",
    "graphite-amber",
    "graphite-scarlet",
    "gruvbox-ember",
    "lime-dusk",
    "monolith",
    "paper-slate",
    "redi-blue",
    "redi-mocha",
    "rose-dusk",
    "teal-dusk",
};

/// Test-only module listing every shipped theme, embedded or installed, so
/// tests can check them all (`ui.theme_presets.every`).
fn allThemePacks(b: *std.Build) *std.Build.Module {
    const files = b.addWriteFiles();
    var source: std.ArrayList(u8) = .empty;
    source.appendSlice(b.allocator, "pub const packs = .{\n") catch @panic("OOM");
    inline for (embedded_themes ++ installed_themes) |id| {
        _ = files.addCopyFile(b.path("assets/themes/" ++ id ++ ".toml"), id ++ ".toml");
        source.appendSlice(b.allocator, "    .{ \"" ++ id ++ "\", @embedFile(\"" ++ id ++ ".toml\") },\n") catch @panic("OOM");
    }
    source.appendSlice(b.allocator, "};\n") catch @panic("OOM");
    return b.createModule(.{ .root_source_file = files.add("theme_packs_all.zig", source.items) });
}

fn buildDate(b: *std.Build) []const u8 {
    const seconds = if (b.graph.environ_map.get("SOURCE_DATE_EPOCH")) |raw|
        std.fmt.parseInt(u64, raw, 10) catch return "unknown"
    else
        std.math.cast(u64, std.Io.Clock.real.now(b.graph.io).toSeconds()) orelse return "unknown";
    if (seconds > 253402300799) return "unknown"; // Last second of year 9999.
    const day = (std.time.epoch.EpochSeconds{ .secs = seconds }).getEpochDay().calculateYearDay();
    const date = day.calculateMonthDay();
    return b.fmt("{d:0>4}-{d:0>2}-{d:0>2}", .{ day.year, date.month.numeric(), date.day_index + 1 });
}

pub fn build(b: *std.Build) void {
    // Freedesktop event-sound themes belong to the data prefix, for both backends.
    const sound_themes = b.addInstallDirectory(.{
        .source_dir = b.path("assets/sounds"),
        .install_dir = .prefix,
        .install_subdir = "share/sounds",
    });
    b.getInstallStep().dependOn(&sound_themes.step);
    b.step("install-sound-themes", "Install only the bundled sound themes").dependOn(&sound_themes.step);
    const target = b.standardTargetOptions(.{});
    const layout = @import("build/install_paths.zig").Layout.init(b, target.result.os.tag);
    const optimize = b.standardOptimizeOption(.{});
    // On FreeBSD the self-hosted backend's executables lack crt1's `environ`, which libc.so.7 needs
    // (a Debug rediwm-cursorgen died at startup, its ReleaseSafe build did not), so LLVM is the default there.
    const use_llvm = b.option(bool, "llvm", "Use LLVM and LLD (default for optimized builds and on FreeBSD)") orelse (optimize != .debug or target.result.os.tag == .freebsd);
    // Debug aid (TESTING.md): redraw every frame whole and log what the damage missed.
    const damage_audit = b.option(bool, "damage-audit", "Compare every frame with a full repaint and log the difference (slow)") orelse false;
    // Debug aid: log the timing of every frame (event, render, commit, presentation).
    const frame_trace = b.option(bool, "frame-trace", "Log per-frame timing for frame scheduling measurements (src/output/frame_trace.zig)") orelse false;
    const trace_options = b.addOptions();
    trace_options.addOption(bool, "frame_trace", frame_trace);
    const trace_mod = trace_options.createModule();
    // Set by scripts/build-wlroots.sh builds on distros without wlroots 0.20
    // (Debian/Ubuntu). pkg-config runs in zig build's own environment, so
    // start it through scripts/with-wlroots.sh to find the prefix.
    const wlroots_prefix = b.option([]const u8, "wlroots-prefix", "Use wlroots and its bundled dependencies from this private prefix (run through scripts/with-wlroots.sh)");

    const c_headers = support.cHeaders(b, target, optimize);
    const wayland = protocols.module(b);
    // Hand-written facades over the parts of xkbcommon and pixman this
    // compositor actually calls; see src/wlr/xkbcommon.zig and
    // src/wlr/pixman.zig. Neither has a package dependency.
    const xkbcommon = b.createModule(.{ .root_source_file = b.path("src/wlr/xkbcommon.zig") });
    const pixman = b.createModule(.{ .root_source_file = b.path("src/wlr/pixman.zig") });
    // Module roots enforce one-way dependencies: shared code cannot import Server.
    const desktop_model = b.createModule(.{ .root_source_file = b.path("src/desktop_model/mod.zig"), .target = target, .optimize = optimize });
    const model_test = b.addRunArtifact(b.addTest(.{ .root_module = desktop_model }));
    b.step("test-desktop-model", "Test backend-independent desktop geometry and layout").dependOn(&model_test.step);
    const memory_mod = b.createModule(.{ .root_source_file = b.path("src/memory/allocator.zig"), .target = target, .optimize = optimize });
    // The OS-specific parts (children, file watching, own path): std only.
    const platform_mod = b.createModule(.{ .root_source_file = b.path("src/platform/mod.zig"), .target = target, .optimize = optimize });
    if (target.result.os.tag == .linux) {
        platform_mod.link_libc = true;
        inline for (.{ "src/platform/safe_fs.c", "src/files/trash_root.c", "src/files/trash_empty.c" }) |source| {
            platform_mod.addCSourceFile(.{ .file = b.path(source), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
        }
    }
    if (target.result.os.tag == .freebsd) {
        platform_mod.link_libc = true;
        platform_mod.addCSourceFile(.{ .file = b.path("src/platform/mounted_root_freebsd.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    }
    // Exact copies of Redinit's exported client/wire modules; no compositor protocol implementation.
    const redi_options = b.addOptions();
    redi_options.addOption([]const u8, "name", "redinit");
    const redi_proto = b.createModule(.{ .root_source_file = b.path("src/platform/redinit_client/ctl_proto.zig"), .target = target, .optimize = optimize });
    redi_proto.addOptions("config", redi_options);
    const redi_client = b.createModule(.{ .root_source_file = b.path("src/platform/redinit_client/ctl_client.zig"), .target = target, .optimize = optimize });
    redi_client.addImport("ctl_proto", redi_proto);
    platform_mod.addImport("redi_ctl", redi_client);
    const i18n_tool = b.addExecutable(.{ .name = "i18n-tool", .root_module = b.createModule(.{ .root_source_file = b.path("tools/i18n.zig"), .target = b.graph.host, .optimize = .safe }) });
    const catalog_compile = b.addRunArtifact(i18n_tool);
    catalog_compile.setCwd(b.path("."));
    catalog_compile.addArg("compile");
    const catalog_source = catalog_compile.addOutputFileArg("catalogs.zig");
    catalog_compile.addDirectoryArg(b.path("po"));
    addCatalogInputs(b, catalog_compile);
    const i18n_mod = b.createModule(.{ .root_source_file = b.path("src/i18n/mod.zig"), .target = target, .optimize = optimize });
    i18n_mod.addAnonymousImport("catalogs", .{ .root_source_file = catalog_source });
    inline for (.{ .{ "extract", "Regenerate the UI message template" }, .{ "check", "Check UI catalogs, placeholders and plural forms" }, .{ "lint", "Check converted UI files for untranslated literals" } }) |entry| {
        const run = b.addRunArtifact(i18n_tool);
        run.setCwd(b.path("."));
        run.addArg(entry[0]);
        b.step("i18n-" ++ entry[0], entry[1]).dependOn(&run.step);
    }
    const border_glow_mod = b.createModule(.{ .root_source_file = b.path("src/border_glow.zig"), .target = target, .optimize = optimize });
    // Public (addModule) so apps in other repositories can depend on this
    // package; see docs/app-kit.md.
    const key_file_mod = b.addModule("key_file", .{ .root_source_file = b.path("src/key_file/mod.zig"), .target = target, .optimize = optimize });
    const ui_mod = b.addModule("ui", .{ .root_source_file = b.path("src/ui/mod.zig"), .target = target, .optimize = optimize, .link_libc = true });
    ui_mod.addImport("key_file", key_file_mod);
    ui_mod.addImport("border_glow", border_glow_mod);
    ui_mod.addImport("i18n", i18n_mod);
    ui_mod.addImport("memory", memory_mod);
    ui_mod.addImport("platform", platform_mod);
    ui_mod.addImport("wayland", wayland);
    ui_mod.addImport("c_gfx", c_headers.gfx);
    ui_mod.linkSystemLibrary("xkbcommon", .{});
    addShellUi(b, ui_mod);
    const host_svg = support.svgLibrary(b, b.graph.host);
    const host = b.graph.host.result;
    const same_abi = target.result.cpu.arch == host.cpu.arch and target.result.os.tag == host.os.tag and target.result.abi == host.abi;
    const target_svg = if (same_abi) host_svg else support.svgLibrary(b, target);
    support.linkSvg(ui_mod, target_svg);
    // RediWM Dark and Light are compiled in as the fallback; every other
    // theme is an installed pack (theme_pack.zig finds share/rediwm/themes).
    inline for (embedded_themes) |id| ui_mod.addAnonymousImport("theme-" ++ id, .{ .root_source_file = b.path("assets/themes/" ++ id ++ ".toml") });
    ui_mod.addImport("theme-packs-all", allThemePacks(b));
    const dbus_mod = b.createModule(.{ .root_source_file = b.path("src/dbus/mod.zig"), .target = target, .optimize = optimize, .link_libc = true });
    dbus_mod.addImport("wayland", wayland);
    dbus_mod.addImport("platform", platform_mod);
    dbus_mod.linkSystemLibrary("wayland-server", .{});
    // Compile and run the nonblocking D-Bus authentication driver tests.
    // Separate from media tests: media itself still uses synchronous startup.
    const dbus_auth_tests_module = b.createModule(.{ .root_source_file = b.path("src/dbus/opener.zig"), .target = target, .optimize = optimize, .link_libc = true });
    dbus_auth_tests_module.addImport("wayland", wayland);
    dbus_auth_tests_module.addImport("platform", platform_mod);
    dbus_auth_tests_module.linkSystemLibrary("wayland-server", .{});
    const dbus_auth_tests = b.addTest(.{ .root_module = dbus_auth_tests_module });
    const run_dbus_auth_tests = b.addRunArtifact(dbus_auth_tests);
    b.step("test-dbus-auth", "Run nonblocking D-Bus authentication and connection opener tests").dependOn(&run_dbus_auth_tests.step);
    const media_tests_module = b.createModule(.{ .root_source_file = b.path("src/media_tests.zig"), .target = target, .optimize = optimize, .link_libc = true });
    media_tests_module.addImport("dbus", dbus_mod);
    media_tests_module.addImport("wayland", wayland);
    media_tests_module.addImport("platform", platform_mod);
    media_tests_module.linkSystemLibrary("wayland-server", .{});
    const media_tests = b.addTest(.{ .root_module = media_tests_module });
    const run_media_tests = b.addRunArtifact(media_tests);
    b.step("test-media", "Run media selection, registry and MPRIS protocol tests").dependOn(&run_media_tests.step);
    const media_bus_module = b.createModule(.{ .root_source_file = b.path("src/media_bus_test.zig"), .target = target, .optimize = optimize, .link_libc = true });
    media_bus_module.addImport("dbus", dbus_mod);
    media_bus_module.addImport("wayland", wayland);
    const media_bus_test = b.addExecutable(.{ .name = "media-bus-test", .root_module = media_bus_module });
    const install_media_fixture = b.addInstallArtifact(media_bus_test, .{});
    b.step("build-media-fixture", "Build the disposable MPRIS integration-test player").dependOn(&install_media_fixture.step);
    const run_media_bus = b.addSystemCommand(&.{ "dbus-run-session", "--" });
    run_media_bus.addArtifactArg(media_bus_test);
    b.step("test-media-bus", "Qualify media discovery on a private D-Bus session").dependOn(&run_media_bus.step);
    const run_media_restart = b.addSystemCommand(&.{"python3"});
    run_media_restart.addFileArg(b.path("tests/media_bus_restart.py"));
    run_media_restart.addArtifactArg(media_bus_test);
    b.step("test-media-restart", "Qualify media lifecycle across a private daemon restart").dependOn(&run_media_restart.step);

    const media_mod = b.createModule(.{ .root_source_file = b.path("src/media_module.zig"), .target = target, .optimize = optimize, .link_libc = true });
    media_mod.addImport("dbus", dbus_mod);
    media_mod.addImport("wayland", wayland);
    media_mod.addImport("platform", platform_mod);
    const config_mod = b.createModule(.{ .root_source_file = b.path("src/config/mod.zig"), .target = target, .optimize = optimize, .link_libc = true });
    config_mod.addImport("key_file", key_file_mod);
    config_mod.addImport("ui", ui_mod);
    config_mod.addImport("platform", platform_mod);
    config_mod.addImport("i18n", i18n_mod);
    config_mod.addImport("xkbcommon", xkbcommon);
    config_mod.linkSystemLibrary("xkbcommon", .{});
    // The standalone-app kit (window host, theme settings and reloads), public
    // like `ui` for apps built outside this repository.
    const app_kit_mod = b.addModule("app_kit", .{ .root_source_file = b.path("src/app_kit/mod.zig"), .target = target, .optimize = optimize, .link_libc = true });
    // One neutral implementation for the shell ABI and standalone app viewports.
    const touchpad_momentum_mod = b.createModule(.{ .root_source_file = b.path("src/app_kit/touchpad_momentum.zig"), .target = target, .optimize = optimize, .link_libc = true });
    app_kit_mod.addImport("touchpad_momentum", touchpad_momentum_mod);
    app_kit_mod.addImport("ui", ui_mod);
    app_kit_mod.addImport("i18n", i18n_mod);
    app_kit_mod.addImport("config", config_mod);
    app_kit_mod.addImport("platform", platform_mod);
    app_kit_mod.addImport("memory", memory_mod);
    app_kit_mod.addImport("wayland", wayland);
    app_kit_mod.addImport("c_gfx", c_headers.gfx);
    inline for (.{ "wayland-client", "xkbcommon" }) |lib| app_kit_mod.linkSystemLibrary(lib, .{});

    const native_renderer = b.option(@import("build/native.zig").Renderer, "native-desktop", "Build the independent desktop with this renderer");
    const ctx: Context = .{
        .b = b,
        .layout = layout,
        .target = target,
        .optimize = optimize,
        .use_llvm = use_llvm,
        .wlroots_prefix = wlroots_prefix,
        // Off on FreeBSD, where the helper is not ported (docs/plans/freebsd.md).
        // Native builds leave the optional helper disabled unless explicitly enabled.
        .transfers = b.option(bool, "transfers", "Build and install the torrent transfers helper (off by default on FreeBSD and in native builds)") orelse (native_renderer == null and target.result.os.tag != .freebsd),
        // rediwm-session and rediwm-dm still run on signalfd, epoll, pidfd and Linux VT ioctls; the FreeBSD
        // port starts the compositor from the console (docs/plans/freebsd.md, D2 and phase 2).
        .display_manager = b.option(bool, "display-manager", "Build and install rediwm-dm (default: on, except on FreeBSD)") orelse (native_renderer == null and target.result.os.tag != .freebsd),
        .login_session = b.option(bool, "login-session", "Build and install rediwm-session (default: on, except on FreeBSD)") orelse (native_renderer == null and target.result.os.tag != .freebsd),
        .host_svg = host_svg,
        .target_svg = target_svg,
        .i18n_tool = i18n_tool,
        .wayland = wayland,
        .xkbcommon = xkbcommon,
        .pixman = pixman,
        .i18n_mod = i18n_mod,
        .ui_mod = ui_mod,
        .app_kit_mod = app_kit_mod,
        .dbus_mod = dbus_mod,
        .platform_mod = platform_mod,
        .config_mod = config_mod,
        .c = c_headers,
        .memory_mod = memory_mod,
        .desktop_model = desktop_model,
        .trace_mod = trace_mod,
        .key_file_mod = key_file_mod,
    };

    const clipboard_pipe_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/clipboard_pipe.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    clipboard_pipe_tests.root_module.addImport("wayland", wayland);
    clipboard_pipe_tests.root_module.addImport("platform", platform_mod);
    clipboard_pipe_tests.root_module.linkSystemLibrary("wayland-server", .{});
    const run_clipboard_pipe_tests = b.addRunArtifact(clipboard_pipe_tests);
    b.step("test-clipboard-pipe", "Test bounded clipboard receive, send and cancellation").dependOn(&run_clipboard_pipe_tests.step);

    const build_info = b.addOptions();
    const manifest = @import("build.zig.zon");
    build_info.addOption([]const u8, "version", manifest.version);
    var exit_code: u8 = undefined;
    const revision = b.runAllowFail(&.{ "git", "rev-parse", "--short=12", "HEAD" }, &exit_code, .ignore) catch "unknown";
    build_info.addOption([]const u8, "commit", std.mem.trim(u8, revision, " \r\n"));
    build_info.addOption([]const u8, "date", buildDate(b));
    const build_info_mod = build_info.createModule();
    const image_worker = apps.addImageWorker(ctx);
    const image_worker_step = if (image_worker) |worker| &worker.step else null;

    if (native_renderer) |renderer| {
        const desktop_module = b.createModule(.{
            .root_source_file = b.path("src/native_desktop.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        ctx.commonImports(desktop_module);
        desktop_module.addImport("key_file", key_file_mod);
        desktop_module.addImport("app_kit", app_kit_mod);
        desktop_module.addImport("touchpad_momentum", touchpad_momentum_mod);
        desktop_module.addImport("wayland", wayland);
        desktop_module.addImport("dbus", dbus_mod);
        desktop_module.addImport("media", media_mod);
        desktop_module.addImport("c_png", c_headers.png);
        desktop_module.addImport("xkbcommon", xkbcommon);
        const xwayland = b.option(bool, "native-xwayland", "Support owned or inherited rootless Xwayland") orelse false;
        const native_kms = b.option(bool, "native-kms", "Include the experimental DRM and libseat output") orelse false;
        const native_apps = b.option(bool, "native-apps", "Include standalone RediWM applications in the native prefix") orelse false;
        const native_recorder = b.option(bool, "native-recorder", "Install the shared screen recorder in the native prefix") orelse native_apps;
        const native_desktop = @import("build/native.zig").add(ctx, desktop_module, renderer, native_kms, xwayland, native_recorder, use_llvm, layout.sysconfdir);
        if (native_recorder) _ = @import("build/recorder.zig").add(ctx);
        if (native_apps) {
            const native_app = apps.add(ctx, video_build.add(ctx).install_step, image_worker_step);
            const helper_tests = b.step("test-native-settings-helpers", "Test the key and firewall helpers that Settings runs");
            native_app.settings.root_module.addImport("build_info", build_info_mod);
            const info = @import("build/system_info.zig").add(ctx, helper_tests);
            @import("build/keys.zig").add(ctx, helper_tests, &.{native_app.settings.root_module});
            @import("build/firewall.zig").add(ctx, helper_tests, &.{native_app.settings.root_module});
            const settings_only = b.step("native-settings-app", "Install the native desktop, Settings and required image decoder for the simulated KMS test");
            settings_only.dependOn(info);
            settings_only.dependOn(&b.addInstallArtifact(native_desktop, .{}).step);
            settings_only.dependOn(&b.addInstallArtifact(native_app.settings, .{}).step);
            // Linux wallpapers use the isolated decoder beside the executable.
            // This narrow prefix must include it, just like the full install.
            if (image_worker_step) |step| settings_only.dependOn(step);
            const wallpaper_install = data.wallpaperInstall(b);
            settings_only.dependOn(wallpaper_install);
            b.getInstallStep().dependOn(wallpaper_install);
            player_build.add(ctx);
            _ = @import("build/gsettings.zig").add(ctx);
            installThemes(b);
        }
        if (b.option(bool, "native-session", "Include the opt-in native session supervisor") orelse false) {
            const native_session = session_build.supervisor(ctx, true, xwayland, native_kms, renderer == .gles);
            b.installArtifact(native_session);
            if (native_kms) {
                const launch_test = b.addSystemCommand(&.{"python3"});
                launch_test.addFileArg(b.path("tests/native_scene/supervised_launch.py"));
                launch_test.addArtifactArg(native_session);
                if (xwayland) launch_test.addArg("--with-xwayland");
                if (renderer == .gles) launch_test.addArg("--with-vulkan-sibling");
                b.step("test-native-supervisor-launch", "Test native physical and nested supervisor selectors, readiness, and locked restart").dependOn(&launch_test.step);
            }
        }
        const channel_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("src/session/native_supervisor_channel.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }) });
        channel_tests.root_module.addImport("platform", platform_mod);
        const selector_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("src/session/native_launch.zig"),
            .target = target,
            .optimize = optimize,
        }) });
        const launch_tests = b.step("test-native-session-launch", "Test native supervisor channel and explicit target selection");
        launch_tests.dependOn(&b.addRunArtifact(channel_tests).step);
        launch_tests.dependOn(&b.addRunArtifact(selector_tests).step);
        const run_native = runCommand(b);
        run_native.addFileArg(support.installed(.bin, "rediwm-native-desktop"));
        run_native.addPassthruArgs();
        b.step("run", "Run the native desktop (pass PARENT native-NAME after --)").dependOn(&run_native.step);
        @import("build/install_paths.zig").writeProgramList(b);
        return;
    }

    // One header-backed module supplies every compositor wlroots binding.
    const wlr_facade = b.createModule(.{
        .root_source_file = b.path("src/wlr/wlr.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    wlr_facade.addImport("wayland", wayland);
    wlr_facade.addImport("desktop_model", desktop_model);
    wlr_facade.addImport("pixman", pixman);
    wlr_facade.addImport("xkbcommon", xkbcommon);
    wlr_facade.linkSystemLibrary("wlroots-0.20", .{});
    wlr_facade.linkSystemLibrary("xcb", .{});
    wlr_facade.linkSystemLibrary("xcb-xinput", .{});
    // Keyboard.setLayoutGroup calls xkbcommon directly (xkb_state_update_latched_locked).
    wlr_facade.linkSystemLibrary("xkbcommon", .{});
    const wlr_c = support.cTranslation(b, target, optimize, b.path("src/wlr/c.h"), &.{"wlroots-0.20"});

    // These public wlroots headers include protocol headers which wlroots
    // does not install. Generate them from the same XML as our Zig bindings.
    inline for (.{ "wlr-output-power-management-unstable-v1", "wlr-layer-shell-unstable-v1" }) |name| {
        const run = b.addSystemCommand(&.{ "wayland-scanner", "server-header" });
        run.addFileArg(b.path("protocol/" ++ name ++ ".xml"));
        const header = run.addOutputFileArg(name ++ "-protocol.h");
        wlr_c.addIncludePath(header.dirname());
    }
    const wlr_c_mod = b.createModule(.{ .root_source_file = wlr_c.getOutput() });
    wlr_facade.addImport("wlr_c", wlr_c_mod);

    const geometry_compare = b.createModule(.{ .root_source_file = b.path("src/wlr/geometry_tests.zig"), .target = target, .optimize = optimize, .link_libc = true });
    geometry_compare.addImport("wlr_c", wlr_c_mod);
    geometry_compare.addImport("desktop_model", desktop_model);
    geometry_compare.linkSystemLibrary("wlroots-0.20", .{});
    const geometry_compare_run = b.addRunArtifact(b.addTest(.{ .root_module = geometry_compare }));
    b.step("test-desktop-model-classic", "Compare neutral geometry against actual wlroots ABI and operations").dependOn(&geometry_compare_run.step);

    const wlroots = wlr_facade;

    installThemes(b);

    const theme_helper = b.addExecutable(.{
        .name = "rediwm-theme",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/theme_main.zig"), .target = target, .optimize = optimize, .link_libc = true }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    theme_helper.root_module.addImport("config", config_mod);
    theme_helper.root_module.addImport("ui", ui_mod);
    theme_helper.root_module.addImport("i18n", i18n_mod);
    theme_helper.root_module.addImport("platform", platform_mod);
    theme_helper.root_module.addCSourceFile(.{ .file = b.path("src/theme_helper/native.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    theme_helper.root_module.linkSystemLibrary("libarchive", .{});
    addThumbCodec(b, theme_helper.root_module);
    theme_helper.root_module.linkSystemLibrary("libwebp", .{});
    b.installArtifact(theme_helper);
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(localizedData(b, i18n_tool, layout.prefix, "data/rediwm-theme.desktop"), .prefix, "share/applications/rediwm-theme.desktop").step);
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("data/rediwm-theme.xml"), .prefix, "share/mime/packages/rediwm-theme.xml").step);

    const protocol_mod = b.createModule(.{
        .root_source_file = b.path("src/ipc/protocol.zig"),
        .target = target,
        .optimize = optimize,
    });

    const compositor = b.addExecutable(.{
        .name = "rediwm",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    compositor.root_module.addImport("protocol", protocol_mod);
    compositor.root_module.addImport("media", media_mod);
    compositor.root_module.addImport("wayland", wayland);
    compositor.root_module.addImport("xkbcommon", xkbcommon);
    compositor.root_module.addImport("wlroots", wlroots);
    compositor.root_module.addImport("pixman", pixman);
    compositor.root_module.addImport("c_pulse", c_headers.pulse);
    compositor.root_module.addImport("c_libinput", c_headers.libinput);
    compositor.root_module.addImport("c_png", c_headers.png);
    compositor.root_module.linkSystemLibrary("wayland-server", .{});
    compositor.root_module.linkSystemLibrary("xkbcommon", .{});
    compositor.root_module.linkSystemLibrary("pixman-1", .{});
    compositor.root_module.linkSystemLibrary("freetype2", .{});
    compositor.root_module.linkSystemLibrary("harfbuzz", .{});
    compositor.root_module.linkSystemLibrary("fontconfig", .{});
    compositor.root_module.linkSystemLibrary("cairo", .{});
    // Pointer/keyboard device config for the control center's Input section
    // (accel speed, natural scroll, tap-to-click).
    compositor.root_module.linkSystemLibrary("libinput", .{});
    compositor.root_module.linkSystemLibrary("libudev", .{});
    compositor.root_module.linkSystemLibrary("png16", .{});
    // On Linux wallpapers and clipboard previews decode in rediwm-image-decode.
    if (target.result.os.tag != .linux) support.addWallpaperCodec(b, compositor.root_module);
    support.addVolumes(b, compositor.root_module, dbus_mod, wayland, platform_mod);
    // PipeWire's PulseAudio-compat client library — see src/audio/pipewire.zig.
    compositor.root_module.linkSystemLibrary("libpulse", .{});
    addBass(b, compositor.root_module);
    addBassDsp(b, target);
    support.addSessionAuth(b, compositor.root_module, layout.sysconfdir);
    compositor.root_module.linkSystemLibrary("xcb", .{});
    compositor.root_module.addCSourceFile(.{ .file = b.path("src/polkit/native.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    const vulkan = b.option(bool, "vulkan", "Build the Vulkan scene backend (default: follow wlroots and Vulkan development files)") orelse blk: {
        const pkg = b.graph.environ_map.get("PKG_CONFIG") orelse "pkg-config";
        var code: u8 = undefined;
        const available = b.runAllowFail(&.{ pkg, "--variable=have_vulkan_renderer", "wlroots-0.20" }, &code, .ignore) catch break :blk false;
        if (!std.mem.eql(u8, std.mem.trim(u8, available, " \r\n"), "true")) break :blk false;
        _ = b.runAllowFail(&.{ pkg, "--exists", "vulkan" }, &code, .ignore) catch break :blk false;
        break :blk true;
    };
    support.addVulkan(compositor.root_module, vulkan);
    const shader_mode = b.option(enum { committed, regenerate }, "shaders", "Source of SPIR-V shader binaries") orelse .committed;
    const shader_embed = b.addSystemCommand(&.{"python3"});
    shader_embed.addFileArg(b.path("tools/scene_shaders.py"));
    shader_embed.addArg("embed");
    const shader_headers = shader_embed.addOutputDirectoryArg("scene-shaders");
    if (shader_mode == .regenerate) shader_embed.addArg("--regenerate");
    shader_embed.addArg("--depfile");
    _ = shader_embed.addDepFileOutputArg("shaders.d");
    compositor.root_module.addIncludePath(shader_headers);
    addGlass(b, compositor.root_module, damage_audit);
    if (frame_trace) compositor.root_module.addCMacro("REDIWM_FRAME_TRACE", "1");
    compositor.root_module.addCSourceFile(.{ .file = b.path("src/gpu_timing.c"), .flags = &.{"-std=c11"} });
    b.step("rediwm", "Build the compositor").dependOn(&compositor.step);

    const install_compositor = b.addInstallArtifact(compositor, .{});
    b.getInstallStep().dependOn(&install_compositor.step);
    const unicode_license = b.addInstallFileWithDir(b.path("src/emoji/UNICODE-LICENSE.txt"), .prefix, "share/licenses/rediwm/UNICODE-LICENSE.txt");
    b.getInstallStep().dependOn(&unicode_license.step);
    const install_compositor_only = b.step("install-compositor", "Install only the compositor, its image decoder and its Unicode data license");
    install_compositor_only.dependOn(&install_compositor.step);
    install_compositor_only.dependOn(&unicode_license.step);
    if (b.option(bool, "private-input-text", "Look for private HarfBuzz and libinput beside the compositor") orelse false)
        compositor.root_module.addRPathSpecial("$ORIGIN/../lib/rediwm-core");
    // Real compositor input path + private native MPRIS fixture.
    const run_media_input = b.addSystemCommand(&.{"python3"});
    run_media_input.addFileArg(b.path("tests/media_keyboard.py"));
    run_media_input.addArtifactArg(compositor);
    run_media_input.addArtifactArg(media_bus_test);
    b.step("test-media-input", "Qualify headless native media keys and MPRIS delivery").dependOn(&run_media_input.step);
    const lifecycle = b.addExecutable(.{
        .name = "desktop-properties-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/desktop_properties_fixture.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    lifecycle.root_module.addImport("rediwm", compositor.root_module);
    lifecycle.root_module.addImport("c_gfx", c_headers.gfx);
    const run_lifecycle = b.addSystemCommand(&.{"python3"});
    run_lifecycle.addFileArg(b.path("tests/desktop_properties_lifecycle.py"));
    run_lifecycle.addArtifactArg(lifecycle);
    b.step("test-desktop-properties-lifecycle", "Check desktop Properties worker teardown").dependOn(&run_lifecycle.step);

    const msg_cli = b.addExecutable(.{
        .name = "rediwm-msg",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/msg/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    msg_cli.root_module.addImport("protocol", protocol_mod);
    msg_cli.root_module.addImport("platform", platform_mod);
    b.installArtifact(msg_cli);

    const backend: @import("build/context.zig").CompositorTests = .{
        .shader_headers = shader_headers,
        .vulkan = vulkan,
        .wlroots = wlroots,
        .protocol_mod = protocol_mod,
    };
    const video = video_build.add(ctx);
    const recorder = @import("build/recorder.zig").add(ctx);
    const app = apps.add(ctx, video.install_step, image_worker_step);
    if (image_worker_step) |step| install_compositor_only.dependOn(step);
    player_build.add(ctx);
    qt_style.add(ctx);
    const files = app.files;
    const images = app.images;
    const monitor = app.monitor;
    const calculator = app.calculator;
    const widget_factory = app.widget_factory;
    const theme_editor = app.theme_editor;
    const settings = app.settings;
    const clock = app.clock;
    const rediterm = app.rediterm;
    const editor = app.editor;
    const pdf = app.pdf;
    const share_picker = app.share_picker;
    if (wlroots_prefix) |prefix| {
        // Installed next to the binaries so both zig-out/ and /usr/local work.
        b.installDirectory(.{
            .source_dir = .{ .cwd_relative = b.pathJoin(&.{ prefix, "runtime" }) },
            .install_dir = .lib,
            .install_subdir = "rediwm",
        });
        for ([_]*std.Build.Step.Compile{ compositor, files, images, share_picker, pdf, editor, monitor, app.logs, calculator, app.paint, widget_factory, theme_editor, settings, clock, app.fonts, app.flow, app.drop, rediterm, theme_helper, video.executable, recorder }) |exe|
            exe.root_module.addRPathSpecial("$ORIGIN/../lib/rediwm");
    }
    data.add(ctx);

    const session = session_build.add(ctx);
    session.ws_mod.addImport("key_file", key_file_mod);

    const settings_helper = @import("build/gsettings.zig").add(ctx);

    const zig_tests = tests.addZig(ctx, session, backend, settings_helper, if (image_worker) |worker| worker.artifact else null);
    zig_tests.test_step.dependOn(&run_clipboard_pipe_tests.step);
    const appimage_registration = b.createModule(.{ .root_source_file = b.path("src/appimage_registration_tests.zig"), .target = target, .optimize = optimize, .link_libc = true });
    appimage_registration.addImport("key_file", key_file_mod);
    appimage_registration.addImport("i18n", i18n_mod);
    appimage_registration.addImport("wayland", wayland);
    appimage_registration.addImport("platform", platform_mod);
    appimage_registration.addImport("dbus", dbus_mod);
    appimage_registration.addImport("c", c_headers.libc);
    appimage_registration.addImport("c_gfx", c_headers.gfx);
    const run_appimage_registration = b.addRunArtifact(b.addTest(.{ .root_module = appimage_registration }));
    b.step("test-appimage-registration", "Test native AppImage launcher and MIME registration without executing images").dependOn(&run_appimage_registration.step);
    zig_tests.test_step.dependOn(&run_appimage_registration.step);
    const native_open_probe = b.addExecutable(.{
        .name = "native-open-probe",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/native_open_probe.zig"), .target = target, .optimize = optimize, .link_libc = true }),
    });
    inline for (.{ .{ "key_file", key_file_mod }, .{ "i18n", i18n_mod }, .{ "wayland", wayland }, .{ "platform", platform_mod }, .{ "dbus", dbus_mod }, .{ "c", c_headers.libc }, .{ "c_gfx", c_headers.gfx } }) |entry| native_open_probe.root_module.addImport(entry[0], entry[1]);
    const native_open_fixture = b.addExecutable(.{
        .name = "native-open-bus-fixture",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    native_open_fixture.root_module.addCSourceFile(.{ .file = b.path("tests/native_open_bus.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    native_open_fixture.root_module.linkSystemLibrary("gio-2.0", .{});
    const native_open_bus = b.addRunArtifact(native_open_fixture);
    native_open_bus.addArtifactArg(native_open_probe);
    const native_open_local = b.addSystemCommand(&.{"python3"});
    native_open_local.addFileArg(b.path("tests/native_file_launch.py"));
    native_open_local.addArtifactArg(native_open_probe);
    const native_open_test = b.step("test-native-file-launch", "Test native local application launch and private-bus delivery");
    native_open_test.dependOn(&native_open_local.step);
    native_open_test.dependOn(&native_open_bus.step);
    zig_tests.test_step.dependOn(&native_open_local.step);
    zig_tests.test_step.dependOn(&native_open_bus.step);
    const install_native_open_probe = b.addInstallArtifact(native_open_probe, .{});
    const build_native_open_fixture = b.step("build-native-file-launch-fixture", "Build native file launcher and private-bus test fixture");
    build_native_open_fixture.dependOn(&install_native_open_probe.step);
    build_native_open_fixture.dependOn(&native_open_fixture.step);
    zig_tests.test_step.dependOn(app.paint_test);
    const run_key_file_tests = b.addRunArtifact(b.addTest(.{ .root_module = key_file_mod }));
    b.step("test-key-file", "Test INI, desktop entries and MIME associations").dependOn(&run_key_file_tests.step);
    zig_tests.test_step.dependOn(&run_key_file_tests.step);
    zig_tests.test_step.dependOn(&model_test.step);
    zig_tests.test_step.dependOn(&geometry_compare_run.step);
    zig_tests.test_step.dependOn(&run_media_tests.step);
    video_build.addTests(ctx, zig_tests.test_step, video.executable);
    @import("build/keys.zig").add(ctx, zig_tests.test_step, &.{ settings.root_module, zig_tests.ui_tests_module });
    @import("build/firewall.zig").add(ctx, zig_tests.test_step, &.{ settings.root_module, zig_tests.ui_tests_module });
    @import("build/printing.zig").add(ctx);
    const ui_tests_module = zig_tests.ui_tests_module;
    settings.root_module.addImport("build_info", build_info_mod);
    ui_tests_module.addImport("build_info", build_info_mod);
    _ = @import("build/system_info.zig").add(ctx, zig_tests.test_step);
    ui_tests_module.addImport("media", media_mod);
    const ipc_tests_module = zig_tests.ipc_tests_module;
    const files_tests = zig_tests.files_tests;
    const images_tests = zig_tests.images_tests;
    const editor_tests = zig_tests.editor_tests;
    const clock_tests = zig_tests.clock_tests;
    const pdf_tests = zig_tests.pdf_tests;
    const session_tests = zig_tests.session_tests;
    const share_picker_tests = zig_tests.share_picker_tests;
    const dbus_tests = zig_tests.dbus_tests;
    const dbus_service = zig_tests.dbus_service;
    const polkit_service = zig_tests.polkit_service;

    inline for (.{ compositor.root_module, ui_tests_module, files_tests.root_module, images_tests.root_module }) |module| {
        module.addImport("key_file", key_file_mod);
    }

    inline for (.{ files_tests, images_tests, editor_tests, pdf_tests, clock_tests }) |suite| ctx.appImports(suite.root_module);
    ctx.clockImports(clock_tests.root_module);
    inline for (.{ compositor.root_module, ui_tests_module, ipc_tests_module, protocol_mod, session_tests.root_module, share_picker_tests.root_module, dbus_tests.root_module }) |module| {
        ctx.commonImports(module);
    }
    inline for (.{ compositor.root_module, ui_tests_module, dbus_tests.root_module, dbus_service.root_module, polkit_service.root_module, session_tests.root_module, share_picker_tests.root_module, files_tests.root_module }) |module| {
        module.addImport("dbus", dbus_mod);
    }

    tests.addC(ctx, zig_tests.test_step, backend);

    const run_cmd = runCommand(b);
    run_cmd.addArtifactArg(compositor);
    // The development run target is always nested in the current Wayland session.
    run_cmd.setEnvironmentVariable("WLR_BACKENDS", "wayland");
    run_cmd.setEnvironmentVariable("WLR_WL_OUTPUTS", "1");
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run the nested compositor (pass a client command after --)");
    run_step.dependOn(&run_cmd.step);
    // Last: it lists every executable registered above.
    @import("build/install_paths.zig").writeProgramList(b);
}

fn installThemes(b: *std.Build) void {
    inline for (installed_themes) |id| {
        b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("assets/themes/" ++ id ++ ".toml"), .prefix, "share/rediwm/themes/" ++ id ++ "/theme.toml").step);
    }
    inline for (.{ "blackout", "gold" }) |id| b.getInstallStep().dependOn(&b.addInstallDirectory(.{
        .source_dir = b.path("assets/themes/" ++ id),
        .install_dir = .prefix,
        .install_subdir = "share/rediwm/themes/" ++ id,
    }).step);
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("assets/wallpapers/wallpaper-gold.png"), .prefix, "share/rediwm/themes/gold/wallpapers/wallpaper-gold.png").step);
}

fn runCommand(b: *std.Build) *std.Build.Step.Run {
    // Autostart and desktop entries can resolve sibling applications on PATH.
    const run_cmd = b.addSystemCommand(&.{ "sh", "-c", "PATH=\"$0:$PATH\" exec \"$@\"" });
    run_cmd.addDirectoryArg(support.installed(.bin, ""));
    run_cmd.step.dependOn(b.getInstallStep());
    return run_cmd;
}
