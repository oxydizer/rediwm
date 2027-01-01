//! The standalone applications built alongside the compositor.

const std = @import("std");
const Context = @import("context.zig").Context;
const support = @import("support.zig");
const addThumbCodec = support.addThumbCodec;
const addFilesTerminal = support.addFilesTerminal;
const addVolumes = support.addVolumes;
const localizedData = support.localizedData;

pub const Apps = struct {
    files: *std.Build.Step.Compile,
    images: *std.Build.Step.Compile,
    monitor: *std.Build.Step.Compile,
    logs: *std.Build.Step.Compile,
    calculator: *std.Build.Step.Compile,
    paint: *std.Build.Step.Compile,
    paint_test: *std.Build.Step,
    widget_factory: *std.Build.Step.Compile,
    theme_editor: *std.Build.Step.Compile,
    settings: *std.Build.Step.Compile,
    drop: *std.Build.Step.Compile,
    clock: *std.Build.Step.Compile,
    fonts: *std.Build.Step.Compile,
    flow: *std.Build.Step.Compile,
    rediterm: *std.Build.Step.Compile,
    editor: *std.Build.Step.Compile,
    pdf: *std.Build.Step.Compile,
    share_picker: *std.Build.Step.Compile,
};

/// Files (with its terminal and transfers helpers), Images, System Monitor,
/// Calculator, Clock, RediTerm, the text editor, the PDF viewer and the share picker, with
/// their desktop entries and build steps.
pub fn add(ctx: Context, video_install_step: *std.Build.Step, image_worker_step: ?*std.Build.Step) Apps {
    const b = ctx.b;
    const target = ctx.target;
    const optimize = ctx.optimize;
    const use_llvm = ctx.use_llvm;
    const i18n_tool = ctx.i18n_tool;
    const wayland = ctx.wayland;
    const files = b.addExecutable(.{
        .name = "rediwm-files",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/files_main.zig"), .target = target, .optimize = optimize, .link_libc = true }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    files.root_module.addImport("wayland", wayland);
    files.root_module.addImport("dbus", ctx.dbus_mod);
    inline for (.{ "wayland-client", "xkbcommon" }) |lib| files.root_module.linkSystemLibrary(lib, .{});
    support.linkPixbuf(files.root_module);
    files.root_module.linkSystemLibrary("libarchive", .{});
    files.root_module.addImport("c_archive", ctx.c.archive);
    addThumbCodec(b, files.root_module);
    addVolumes(b, files.root_module, ctx.dbus_mod, ctx.wayland, ctx.platform_mod);
    addFilesTerminal(b, files.root_module, false);
    const terminal_license = b.addInstallFileWithDir(b.dependency("vterm", .{}).path("LICENSE"), .prefix, "share/licenses/rediwm/libvterm-LICENSE");
    b.getInstallStep().dependOn(&terminal_license.step);
    const install_files = b.addInstallArtifact(files, .{});
    // Advertises rediwm-files to the start menu's applications scanner
    // (src/start_menu/applications.zig) and to any other XDG-aware
    // launcher. Its icon is installed in the hicolor fallback theme so the
    // start menu and taskbar can resolve the desktop entry's Icon name.
    const install_files_desktop_entry = b.addInstallFileWithDir(
        localizedData(b, i18n_tool, ctx.layout.prefix, "data/rediwm-files.desktop"),
        .prefix,
        "share/applications/rediwm-files.desktop",
    );
    b.getInstallStep().dependOn(&install_files.step);
    b.getInstallStep().dependOn(&install_files_desktop_entry.step);
    const install_files_icon = b.addInstallFileWithDir(
        b.path("assets/icons/redi-fm-icon.png"),
        .prefix,
        "share/icons/hicolor/128x128/apps/redi-fm-icon.png",
    );
    b.getInstallStep().dependOn(&install_files_icon.step);
    // rediwm-files links neither wlroots-server nor libinput/libpulse, so it
    // can be built (and its dependencies checked) without the rest of this
    // repository's toolchain. `zig build` (the default `install` step) still
    // builds everything, this only adds a narrower entry point.
    const files_step = b.step("files", "Build the standalone Files and image viewer clients");
    files_step.dependOn(&install_files.step);
    files_step.dependOn(video_install_step);
    if (ctx.transfers) {
        const library = b.addLibrary(.{
            .name = "torrent-helper",
            .linkage = .static,
            // The debug backend's code does not link: it lacks __cmptf2.
            .use_llvm = true,
            .root_module = torrentModule(ctx, "src/torrent_helper_main.zig"),
        });
        library.bundle_compiler_rt = true;
        library.bundle_ubsan_rt = true;
        const torrent_binary = linkBridge(b, optimize, &.{library.getEmittedBin()}, "rediwm-transfers");
        const install_torrents = b.addInstallFileWithDir(torrent_binary, .bin, "rediwm-transfers");
        b.getInstallStep().dependOn(&install_torrents.step);
        const torrent_license = b.addInstallFileWithDir(b.path("src/files/torrent/LICENSE.libtorrent"), .prefix, "share/licenses/rediwm/libtorrent-LICENSE");
        b.getInstallStep().dependOn(&torrent_license.step);
        files_step.dependOn(&install_torrents.step);
        files_step.dependOn(&torrent_license.step);
        const transfers_entry = b.addInstallFileWithDir(localizedData(b, i18n_tool, ctx.layout.prefix, "data/rediwm-transfers.desktop"), .prefix, "share/applications/rediwm-transfers.desktop");
        b.getInstallStep().dependOn(&transfers_entry.step);
        files_step.dependOn(&transfers_entry.step);
        const test_torrents = b.step("test-files-torrents", "Test real loopback transfers");
        const torrent_engine_test = b.addSystemCommand(&.{ "python3", "tests/files_torrents.py" });
        torrent_engine_test.step.dependOn(b.getInstallStep());
        test_torrents.dependOn(&torrent_engine_test.step);
        // Without Python's libtorrent module, so it does not wait for the engine
        // test, which cannot start without it.
        const torrent_contract_test = b.addSystemCommand(&.{ "python3", "tests/files_torrent_contract.py" });
        torrent_contract_test.step.dependOn(b.getInstallStep());
        test_torrents.dependOn(&torrent_contract_test.step);
        // Everything that asks the helper to delete, and only that.
        const test_deletion = b.step("test-files-torrents-deletion", "Test deleting transfers");
        inline for (.{ "files_torrent_recovery", "files_torrent_deletion" }) |name| {
            const deletion_test = b.addSystemCommand(&.{ "python3", "tests/" ++ name ++ ".py" });
            deletion_test.step.dependOn(b.getInstallStep());
            test_deletion.dependOn(&deletion_test.step);
        }
        test_torrents.dependOn(test_deletion);
        // The helper in Zig and its C interface to libtorrent. These are Zig tests,
        // but the system's compiler links them, like the helper.
        const bridge_tests = b.addTest(.{
            .emit_object = true,
            .use_llvm = true, // As above.
            .root_module = torrentModule(ctx, "src/torrent_helper_tests.zig"),
        });
        // A Zig object needs Zig's compiler-rt, and only a library brings it along.
        const compiler_rt = b.addLibrary(.{
            .name = "torrent-compiler-rt",
            .linkage = .static,
            .root_module = b.createModule(.{ .root_source_file = b.addWriteFiles().add("empty.zig", ""), .target = target, .optimize = optimize, .pic = true }),
        });
        compiler_rt.bundle_compiler_rt = true;
        compiler_rt.bundle_ubsan_rt = true;
        const loopback_only = b.addObject(.{
            .name = "torrent-network",
            .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .pic = true, .sanitize_c = .off }),
        });
        loopback_only.root_module.addCSourceFile(.{ .file = b.path("tests/torrent_network.c") });
        const bridge_program = linkBridge(b, optimize, &.{ bridge_tests.getEmittedBin(), loopback_only.getEmittedBin(), compiler_rt.getEmittedBin() }, "torrent-bridge-tests");
        const run_bridge_tests = std.Build.Step.Run.create(b, "run torrent bridge tests");
        run_bridge_tests.addFileArg(bridge_program);
        const test_bridge = b.step("test-files-torrents-bridge", "Test the torrent helper in Zig and its C interface to libtorrent");
        test_bridge.dependOn(&run_bridge_tests.step);
        test_torrents.dependOn(test_bridge);
        // A torrent opened as a folder in a headless session.
        const torrent_browse_test = b.addSystemCommand(&.{ "python3", "tests/files_torrent_browse.py" });
        torrent_browse_test.step.dependOn(b.getInstallStep());
        torrent_browse_test.step.dependOn(&torrent_engine_test.step);
        test_torrents.dependOn(&torrent_browse_test.step);
    }
    files_step.dependOn(&install_files_desktop_entry.step);
    files_step.dependOn(&terminal_license.step);
    const terminal_scope = b.addLibrary(.{
        .name = "terminal-scope",
        .linkage = .static,
        .root_module = b.createModule(.{ .root_source_file = b.path("src/terminal_scope.zig"), .target = target, .optimize = optimize, .link_libc = true }),
    });
    terminal_scope.root_module.addImport("dbus", ctx.dbus_mod);
    terminal_scope.root_module.addImport("wayland", wayland);
    const terminal_child = b.addExecutable(.{
        .name = "rediwm-files-terminal",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    terminal_child.root_module.linkLibrary(terminal_scope);
    terminal_child.root_module.addCSourceFile(.{ .file = b.path("src/files/terminal/child.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    b.step("build-terminal-child", "Build the terminal child helper without its GUI").dependOn(&terminal_child.step);
    const scope_bus_fixture = b.addExecutable(.{
        .name = "terminal-scope-bus-fixture",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    scope_bus_fixture.root_module.addCSourceFile(.{ .file = b.path("tests/terminal_scope_bus.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    scope_bus_fixture.root_module.linkSystemLibrary("gio-2.0", .{});
    const scope_bus_test = b.addRunArtifact(scope_bus_fixture);
    scope_bus_test.addArtifactArg(terminal_child);
    b.step("test-terminal-scope-bus", "Test native terminal scope placement against a private fake user manager").dependOn(&scope_bus_test.step);
    b.step("build-terminal-scope-bus", "Compile the terminal scope private-bus fixture").dependOn(&scope_bus_fixture.step);
    const install_terminal = b.addInstallArtifact(terminal_child, .{});
    b.getInstallStep().dependOn(&install_terminal.step);
    files_step.dependOn(&install_terminal.step);
    const bash_hook = b.addLibrary(.{
        .name = "rediwm-files-bash",
        .linkage = .dynamic,
        .root_module = b.createModule(.{ .target = target, .optimize = .fast, .link_libc = true, .sanitize_c = .off }),
    });
    bash_hook.root_module.addCSourceFile(.{ .file = b.path("src/files/terminal/bash.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    bash_hook.root_module.linkSystemLibrary("readline", .{});
    const install_bash = b.addInstallArtifact(bash_hook, .{ .dest_dir = .{ .override = .lib }, .dest_sub_path = "rediwm/files-bash.so", .dylib_symlinks = false });
    b.getInstallStep().dependOn(&install_bash.step);
    files_step.dependOn(&install_bash.step);

    const images = b.addExecutable(.{
        .name = "rediwm-images",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/images_main.zig"), .target = target, .optimize = optimize, .link_libc = true }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    images.root_module.addImport("wayland", wayland);
    inline for (.{ "wayland-client", "xkbcommon" }) |lib| images.root_module.linkSystemLibrary(lib, .{});
    support.linkPixbuf(images.root_module);
    const install_images = b.addInstallArtifact(images, .{});
    const images_entry = b.addInstallFileWithDir(localizedData(b, i18n_tool, ctx.layout.prefix, "data/rediwm-images.desktop"), .prefix, "share/applications/rediwm-images.desktop");
    b.getInstallStep().dependOn(&install_images.step);
    b.getInstallStep().dependOn(&images_entry.step);
    const images_step = b.step("images", "Build the standalone image viewer");
    images_step.dependOn(&install_images.step);
    images_step.dependOn(&images_entry.step);
    files_step.dependOn(&install_images.step);
    files_step.dependOn(&images_entry.step);

    if (image_worker_step) |step| {
        files_step.dependOn(step);
        images_step.dependOn(step);
    }

    const monitor = utility(ctx, "monitor", "system_monitor", "System Monitor");
    const logs = utility(ctx, "logs", "logs", "RediLogs");
    logs.root_module.addImport("c_logs", support.cHeader(b, target, optimize, b.path("src/c/logs.h"), &.{}));
    const calculator = utility(ctx, "calculator", "calculator", "Calculator");
    const paint = utility(ctx, "paint", "paint", "Paint");
    const paint_tests = b.createModule(.{
        .root_source_file = b.path("src/paint_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    for ([_]*std.Build.Module{ paint.root_module, paint_tests }) |module| {
        ctx.appImports(module);
        module.addImport("dbus", ctx.dbus_mod);
        if (module == paint_tests) module.addImport("wayland", wayland);
        module.addCSourceFile(.{ .file = b.path("src/paint/export_codec.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
        inline for (.{ "libjpeg", "libwebp", "wayland-server" }) |lib| module.linkSystemLibrary(lib, .{});
    }
    const paint_test = b.step("test-paint", "Test Paint strokes, layers, project codecs and editing history");
    paint_test.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = paint_tests })).step);
    // Every shared control in every state, for theme authors and the theme editor.
    const widget_factory = utility(ctx, "widget-factory", "widget_factory", "Widget Factory");
    // Theme packs: the Material, each item's tokens, the TOML, a nested preview session.
    const theme_editor = utility(ctx, "theme-editor", "theme_editor", "Theme Editor");
    const drop = utility(ctx, "drop", "drop", "RediDrop");
    drop.root_module.addImport("c_drop", support.cHeader(b, target, optimize, b.path("src/c/drop.h"), &.{}));
    inline for (.{ "gnutls", "libmicrohttpd", "libqrencode" }) |lib| drop.root_module.linkSystemLibrary(lib, .{});
    drop.root_module.addCSourceFiles(.{ .files = &.{
        "src/drop/identity.c", "src/drop/network.c", "src/drop/queue.c", "src/drop/send.c", "src/drop/server.c",
    }, .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    const clock = utility(ctx, "clock", "clock", "Clock");
    const fonts = utility(ctx, "fonts", "fonts", "RediFonts");
    fonts.root_module.linkSystemLibrary("pangocairo", .{});
    fonts.root_module.addCSourceFile(.{ .file = b.path("src/fonts/preview.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    const flow = utility(ctx, "flow", "flow", "RediFlow");
    addVolumes(b, flow.root_module, ctx.dbus_mod, ctx.wayland, ctx.platform_mod);
    flow.root_module.addImport("dbus", ctx.dbus_mod);
    inline for (.{ "libpng16", "libwebp", "libpulse", "gio-2.0" }) |lib| flow.root_module.linkSystemLibrary(lib, .{});
    flow.root_module.addCSourceFiles(.{ .files = &.{ "src/flow/audio.c", "src/flow/convert.c", "src/flow/power.c", "src/flow/desktop.c" }, .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    const settings = utility(ctx, "settings", "settings", "Settings");

    // RediTerm runs the Files terminal engine and its PTY helper.
    const rediterm = b.addExecutable(.{
        .name = "rediwm-terminal",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/rediterm_main.zig"), .target = target, .optimize = optimize, .link_libc = true }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    rediterm.root_module.addImport("wayland", wayland);
    inline for (.{ "wayland-client", "xkbcommon" }) |lib| rediterm.root_module.linkSystemLibrary(lib, .{});
    addFilesTerminal(b, rediterm.root_module, false);
    const install_rediterm = b.addInstallArtifact(rediterm, .{});
    const rediterm_entry = b.addInstallFileWithDir(localizedData(b, i18n_tool, ctx.layout.prefix, "data/rediwm-terminal.desktop"), .prefix, "share/applications/rediwm-terminal.desktop");
    const rediterm_icon = b.addInstallFileWithDir(b.path("data/rediwm-terminal.svg"), .prefix, "share/icons/hicolor/scalable/apps/rediwm-terminal.svg");
    const rediterm_step = b.step("terminal", "Build RediTerm, the standalone terminal");
    const terminal_header_tests = b.addTest(.{ .root_module = rediterm.root_module, .filters = &.{"RediTerm CSD titlebar owns"} });
    b.step("test-terminal-header", "Test Terminal client titlebar tabs and actual Cairo/body painting").dependOn(&b.addRunArtifact(terminal_header_tests).step);
    const lantern_license = b.addInstallFileWithDir(b.path("src/files/terminal/LICENSE.lantern-cursor"), .prefix, "share/licenses/rediwm/lantern-cursor-LICENSE");
    inline for (.{ &install_rediterm.step, &lantern_license.step, &rediterm_entry.step, &rediterm_icon.step, &install_terminal.step, &terminal_license.step }) |step| {
        b.getInstallStep().dependOn(step);
        rediterm_step.dependOn(step);
    }
    // Shell integration for Bash and zsh, found through $ORIGIN/../share/rediwm.
    // zsh reads it through ZDOTDIR, so its entry file is named .zshenv there.
    inline for (.{
        .{ "bash/rediterm.bash", "bash/rediterm.bash" },
        .{ "zsh/zshenv", "zsh/.zshenv" },
        .{ "zsh/rediterm.zsh", "zsh/rediterm.zsh" },
    }) |file| {
        const install = b.addInstallFileWithDir(b.path("data/shell-integration/" ++ file[0]), .prefix, "share/rediwm/shell-integration/" ++ file[1]);
        b.getInstallStep().dependOn(&install.step);
        rediterm_step.dependOn(&install.step);
    }

    const editor = b.addExecutable(.{
        .name = "rediwm-editor",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/editor_main.zig"), .target = target, .optimize = optimize, .link_libc = true }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    editor.root_module.addImport("wayland", wayland);
    inline for (.{ "wayland-client", "xkbcommon", "pangocairo", "glib-2.0" }) |lib| editor.root_module.linkSystemLibrary(lib, .{});
    const install_editor = b.addInstallArtifact(editor, .{});
    const editor_entry = b.addInstallFileWithDir(localizedData(b, i18n_tool, ctx.layout.prefix, "data/rediwm-editor.desktop"), .prefix, "share/applications/rediwm-editor.desktop");
    b.getInstallStep().dependOn(&install_editor.step);
    b.getInstallStep().dependOn(&editor_entry.step);
    const editor_step = b.step("editor", "Build the standalone text editor");
    editor_step.dependOn(&install_editor.step);
    editor_step.dependOn(&editor_entry.step);
    files_step.dependOn(&install_editor.step);
    files_step.dependOn(&editor_entry.step);

    const pdf = b.addExecutable(.{
        .name = "rediwm-pdf",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/pdf_main.zig"), .target = target, .optimize = optimize, .link_libc = true }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    pdf.root_module.addImport("wayland", wayland);
    pdf.root_module.addImport("dbus", ctx.dbus_mod);
    pdf.root_module.addCSourceFile(.{ .file = b.path("src/pdf/sandbox.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    pdf.root_module.addCSourceFile(.{ .file = b.path("src/pdf/print.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    inline for (.{ "wayland-client", "wayland-server", "poppler-glib", "cairo", "gobject-2.0", "glib-2.0", "xkbcommon" }) |lib| pdf.root_module.linkSystemLibrary(lib, .{});
    const install_pdf = b.addInstallArtifact(pdf, .{});
    const pdf_entry = b.addInstallFileWithDir(localizedData(b, i18n_tool, ctx.layout.prefix, "data/rediwm-pdf.desktop"), .prefix, "share/applications/rediwm-pdf.desktop");
    b.getInstallStep().dependOn(&install_pdf.step);
    b.getInstallStep().dependOn(&pdf_entry.step);
    const pdf_step = b.step("pdf", "Build the standalone PDF viewer");
    pdf_step.dependOn(&install_pdf.step);
    pdf_step.dependOn(&pdf_entry.step);

    const share_picker = b.addExecutable(.{
        .name = "rediwm-share-picker",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/share_picker_main.zig"), .target = target, .optimize = optimize, .link_libc = true }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    share_picker.root_module.addImport("wayland", wayland);
    inline for (.{ "wayland-client", "xkbcommon" }) |lib| share_picker.root_module.linkSystemLibrary(lib, .{});
    b.installArtifact(share_picker);
    inline for (.{ files, images, editor, logs, flow, rediterm }) |app| app.root_module.addImport("key_file", ctx.key_file_mod);
    inline for (.{ files, images, editor, pdf, share_picker, monitor, logs, calculator, widget_factory, theme_editor, drop, clock, fonts, flow, rediterm }) |app|
        ctx.appImports(app.root_module);
    ctx.clockImports(clock.root_module);
    ctx.appImports(settings.root_module);
    ctx.clockImports(settings.root_module);
    settings.root_module.addImport("key_file", ctx.key_file_mod);
    settings.root_module.addImport("xkbcommon", ctx.xkbcommon);
    settings.root_module.addImport("c_pulse", ctx.c.pulse);
    settings.root_module.addImport("c_png", ctx.c.png);
    settings.root_module.linkSystemLibrary("png16", .{});
    settings.root_module.linkSystemLibrary("libpulse", .{});
    if (target.result.os.tag != .linux) support.addWallpaperCodec(b, settings.root_module);
    settings.root_module.addCSourceFile(.{ .file = b.path("src/polkit/native.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    return .{ .files = files, .images = images, .monitor = monitor, .calculator = calculator, .paint = paint, .paint_test = paint_test, .logs = logs, .widget_factory = widget_factory, .theme_editor = theme_editor, .settings = settings, .drop = drop, .clock = clock, .fonts = fonts, .flow = flow, .rediterm = rediterm, .editor = editor, .pdf = pdf, .share_picker = share_picker };
}

/// The native desktop needs this worker even without the standalone apps.
/// Non-Linux builds retain their existing codec path.
pub fn addImageWorker(ctx: Context) ?*std.Build.Step.InstallArtifact {
    const b = ctx.b;
    const target = ctx.target;
    const optimize = ctx.optimize;
    const use_llvm = ctx.use_llvm;
    if (target.result.os.tag != .linux) return null;
    const image_worker = b.addExecutable(.{
        .name = "rediwm-image-decode",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/svg_decode_main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    image_worker.root_module.addImport("platform", ctx.platform_mod);
    support.linkSvg(image_worker.root_module, ctx.target_svg);
    inline for (.{ "webp", "gif", "tiff" }, .{ "libwebp", "gif", "libtiff-4" }) |codec, lib| {
        image_worker.root_module.addCSourceFile(.{ .file = b.path("src/images/" ++ codec ++ "_codec.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
        image_worker.root_module.linkSystemLibrary(lib, .{});
    }
    image_worker.root_module.addCSourceFile(.{ .file = b.path("src/images/icc_codec.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    inline for (.{ "lcms2", "libwebpdemux" }) |lib| image_worker.root_module.linkSystemLibrary(lib, .{});
    support.addThumbCodec(b, image_worker.root_module);
    support.addWallpaperCodec(b, image_worker.root_module);
    const install_image_worker = b.addInstallArtifact(image_worker, .{});
    b.getInstallStep().dependOn(&install_image_worker.step);
    const svg_decode_tests = b.addSystemCommand(&.{"python3"});
    svg_decode_tests.addFileArg(b.path("tests/svg_decode.py"));
    svg_decode_tests.addArtifactArg(image_worker);
    const photo_decode_tests = b.addSystemCommand(&.{"python3"});
    photo_decode_tests.addFileArg(b.path("tests/photo_decode.py"));
    photo_decode_tests.addArtifactArg(image_worker);
    const test_image_decode_step = b.step("test-image-decode", "Exercise the isolated image decoder");
    test_image_decode_step.dependOn(&svg_decode_tests.step);
    test_image_decode_step.dependOn(&photo_decode_tests.step);
    const format_decode_tests = b.addSystemCommand(&.{"python3"});
    format_decode_tests.addFileArg(b.path("tests/format_decode.py"));
    format_decode_tests.addArtifactArg(image_worker);
    test_image_decode_step.dependOn(&format_decode_tests.step);
    b.step("test-svg-decode", "Exercise the isolated image decoder").dependOn(&svg_decode_tests.step);
    return install_image_worker;
}

/// App-kit utilities have matching desktop IDs, executable and icon names.
fn utility(ctx: Context, comptime name: []const u8, comptime source: []const u8, comptime title: []const u8) *std.Build.Step.Compile {
    const b = ctx.b;
    const id = "rediwm-" ++ name;
    const app = b.addExecutable(.{
        .name = id,
        .root_module = b.createModule(.{ .root_source_file = b.path("src/" ++ source ++ "_main.zig"), .target = ctx.target, .optimize = ctx.optimize, .link_libc = true }),
        .use_llvm = ctx.use_llvm,
        .use_lld = ctx.use_llvm,
    });
    app.root_module.addImport("wayland", ctx.wayland);
    inline for (.{ "wayland-client", "xkbcommon" }) |lib| app.root_module.linkSystemLibrary(lib, .{});
    const binary = b.addInstallArtifact(app, .{});
    const entry = b.addInstallFileWithDir(localizedData(b, ctx.i18n_tool, ctx.layout.prefix, "data/" ++ id ++ ".desktop"), .prefix, "share/applications/" ++ id ++ ".desktop");
    const icon = if (comptime std.mem.eql(u8, name, "logs"))
        b.addInstallFileWithDir(b.path("data/rediwm-logs.png"), .prefix, "share/icons/hicolor/256x256/apps/" ++ id ++ ".png")
    else if (comptime std.mem.eql(u8, name, "settings"))
        b.addInstallFileWithDir(b.path("assets/icons/rediwm-settings.png"), .prefix, "share/icons/hicolor/128x128/apps/" ++ id ++ ".png")
    else
        b.addInstallFileWithDir(b.path("data/" ++ id ++ ".svg"), .prefix, "share/icons/hicolor/scalable/apps/" ++ id ++ ".svg");
    const build_step = b.step(name, "Build the standalone " ++ title);
    inline for (.{ &binary.step, &entry.step, &icon.step }) |step| {
        b.getInstallStep().dependOn(step);
        build_step.dependOn(step);
    }
    return app;
}

/// The system's C++ compiler with libtorrent, for the caller's sources and "-o":
/// it has the C++ ABI of the distribution's libtorrent-rasterbar. Zig's does not.
fn linkTorrent(b: *std.Build, optimize: std.lang.Optimize) *std.Build.Step.Run {
    const link = b.addSystemCommand(&.{"sh"});
    link.addFileArg(b.path("build/transfers.sh"));
    link.addArg(if (optimize == .debug) "-O0" else "-O2");
    link.addArg("-g");
    link.addArg("-D_GLIBCXX_ASSERTIONS");
    link.addArg("-fstack-protector-strong");
    if (optimize != .debug) {
        // Distro compilers may predefine fortification; replace it explicitly.
        link.addArg("-U_FORTIFY_SOURCE");
        link.addArg("-D_FORTIFY_SOURCE=3");
    }
    return link;
}

/// Zig code for a program that the system's compiler links with the bridge.
fn torrentModule(ctx: Context, root: []const u8) *std.Build.Module {
    const b = ctx.b;
    // That compiler makes position-independent programs.
    const module = b.createModule(.{ .root_source_file = b.path(root), .target = ctx.target, .optimize = ctx.optimize, .link_libc = true, .pic = true });
    module.addImport("bridge", support.cHeader(b, ctx.target, ctx.optimize, b.path("src/files/torrent/bridge.h"), &.{}));
    module.addImport("c", ctx.c.libc);
    module.addImport("dbus", ctx.dbus_mod);
    module.addImport("key_file", ctx.key_file_mod);
    module.addImport("platform", ctx.platform_mod);
    module.addImport("wayland", ctx.wayland);
    return module;
}

fn linkBridge(b: *std.Build, optimize: std.lang.Optimize, objects: []const std.Build.LazyPath, name: []const u8) std.Build.LazyPath {
    const link = linkTorrent(b, optimize);
    link.addArg("-Wl,-z,noexecstack");
    link.addFileArg(b.path("src/files/torrent/bridge.cpp"));
    link.addFileInput(b.path("src/files/torrent/bridge.h"));
    for (objects) |object| link.addFileArg(object);
    // For src/dbus, which runs on libwayland's event loop.
    link.addArg("-lwayland-server");
    link.addArg("-o");
    return link.addOutputFileArg(name);
}
