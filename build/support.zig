//! Small build helpers: translated C headers, C sources and assets shared by
//! several artifacts, localized data files and the catalog inputs.

const std = @import("std");

/// C headers as modules: Zig 0.17 has no @cImport. Each translates one header
/// root under src/c/ (src/wlr/c.h for wlroots). The module is created without
/// the translation's link objects, so importing one never links its libraries:
/// artifacts link what they call. pkg-config only supplies include paths.
pub const CHeaders = struct {
    /// libc and Linux (`c`).
    libc: *std.Build.Module,
    /// libc, cairo, fontconfig, freetype, harfbuzz, xkbcommon (`c_gfx`).
    gfx: *std.Build.Module,
    pulse: *std.Build.Module,
    libinput: *std.Build.Module,
    png: *std.Build.Module,
    archive: *std.Build.Module,
    /// FFmpeg, libva and libdrm (`c_av`), for rediwm-video.
    av: *std.Build.Module,
    /// GBM and DRM fourcc (`c_gbm`), for the recorder's capture pool.
    gbm: *std.Build.Module,
};

pub const gfx_libs = [_][]const u8{ "cairo", "fontconfig", "freetype2", "harfbuzz", "xkbcommon" };

pub fn cHeaders(build: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) CHeaders {
    return .{
        .libc = cHeader(build, target, optimize, build.path("src/c/libc.h"), &.{}),
        .gfx = cHeader(build, target, optimize, build.path("src/c/gfx.h"), &gfx_libs),
        .pulse = cHeader(build, target, optimize, build.path("src/c/pulse.h"), &.{"libpulse"}),
        .libinput = cHeader(build, target, optimize, build.path("src/c/libinput.h"), &.{ "libinput", "libudev" }),
        .png = cHeader(build, target, optimize, build.path("src/c/png.h"), &.{"libpng16"}),
        .archive = cHeader(build, target, optimize, build.path("src/c/archive.h"), &.{"libarchive"}),
        .av = cHeader(build, target, optimize, build.path("src/c/av.h"), &av_libs),
        .gbm = cHeader(build, target, optimize, build.path("src/c/gbm.h"), &.{ "gbm", "libdrm" }),
    };
}

/// What rediwm-video links; `c_av` translates their headers.
pub const av_libs = [_][]const u8{ "libavformat", "libavcodec", "libavutil", "libswscale", "libswresample", "libva", "libva-drm", "libdrm" };

pub fn cHeader(build: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, header: std.Build.LazyPath, libs: []const []const u8) *std.Build.Module {
    return build.createModule(.{ .root_source_file = cTranslation(build, target, optimize, header, libs).getOutput() });
}

pub fn cTranslation(build: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, header: std.Build.LazyPath, libs: []const []const u8) *std.Build.Step.TranslateC {
    const translate = build.addTranslateC(.{ .root_source_file = header, .target = target, .optimize = optimize });
    for (libs) |lib| translate.linkSystemLibrary(lib, .{});
    return translate;
}

/// A directory under the install prefix as a Run argument. The prefix is known
/// only when the build runs, so it cannot be a string.
pub fn installed(base: enum { prefix, bin }, sub_path: []const u8) std.Build.LazyPath {
    return .{ .relative = .{ .base = switch (base) {
        .prefix => .install_prefix,
        .bin => .install_bin,
    }, .sub_path = sub_path } };
}

pub fn addBass(build: *std.Build, module: *std.Build.Module) void {
    module.linkSystemLibrary("libpipewire-0.3", .{});
    module.addCSourceFile(.{ .file = build.path("src/audio/bass.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra" } });
}

/// The bass boost DSP, a LADSPA plugin that bass.c loads into its
/// filter-chain from lib/rediwm/ladspa next to the binaries.
pub fn addBassDsp(build: *std.Build, target: std.Build.ResolvedTarget) void {
    const dsp = build.addLibrary(.{
        .name = "rediwm-bass",
        .linkage = .dynamic,
        // Realtime audio code: optimized in every build mode, and no UBSan
        // runtime for PipeWire's dlopen to resolve.
        .root_module = build.createModule(.{ .target = target, .optimize = .fast, .link_libc = true, .sanitize_c = .off }),
    });
    dsp.root_module.addCSourceFile(.{ .file = build.path("src/audio/bass_dsp.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra" } });
    dsp.root_module.linkSystemLibrary("m", .{});
    build.getInstallStep().dependOn(&build.addInstallArtifact(dsp, .{
        .dest_dir = .{ .override = .lib },
        .dest_sub_path = "rediwm/ladspa/rediwm-bass.so",
        .dylib_symlinks = false,
    }).step);
}

/// projection.c and its parts (projection_internal.h); projection_test.c
/// includes them all.
pub const projection_sources = [_][]const u8{ "src/projection.c", "src/projection_props.c", "src/projection_resolve.c", "src/projection_present.c", "src/projection_pass.c", "src/projection_pick.c" };

/// scene_output.c and its parts (scene_output_internal.h).
pub const scene_output_sources = [_][]const u8{ "src/scene_output.c", "src/scene_output_collect.c", "src/scene_output_effects.c", "src/scene_output_contrast.c", "src/scene_output_draw.c", "src/scene_output_panorama.c", "src/scene_output_cover_flow.c", "src/scene_output_ribbon.c", "src/scene_output_snapshot.c", "src/scene_output_async.c" };

pub fn addVulkan(module: *std.Build.Module, enabled: bool) void {
    if (!enabled) return;
    module.addCMacro("REDIWM_HAS_VULKAN", "1");
    module.linkSystemLibrary("vulkan", .{});
    module.addCSourceFiles(.{ .files = &.{
        "src/vk/renderer.c", "src/vk/formats.c", "src/vk/upload.c", "src/vk/read.c",
        "src/vk/device.c",   "src/vk/cache.c",   "src/vk/timing.c", "src/vk/pipeline.c",
        "src/vk/policy.c",   "src/vk/image.c",   "src/vk/frame.c",  "src/vk/texture.c",
        "src/vk/draw.c",     "src/vk/export.c",
    }, .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
}

pub fn addRenderDevice(module: *std.Build.Module) void {
    module.linkSystemLibrary("gbm", .{});
    module.linkSystemLibrary("libdrm", .{});
    module.addCSourceFiles(.{ .files = &.{ "src/gles/interop.c", "src/gles/renderer.c", "src/render_device.c", "src/gles/export.c", "src/gles/buffer.c", "src/gles/formats.c", "src/gles/read.c", "src/gles/texture.c" }, .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
}

pub fn addSceneNodes(module: *std.Build.Module) void {
    module.addCSourceFiles(.{ .files = &.{ "src/node.c", "src/node_wlr.c" }, .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
}

pub fn addGlass(build: *std.Build, module: *std.Build.Module, damage_audit: bool) void {
    module.linkSystemLibrary("wlroots-0.20", .{});
    addRenderDevice(module);
    module.linkSystemLibrary("egl", .{});
    module.linkSystemLibrary("glesv2", .{});
    module.addCSourceFiles(.{ .files = &projection_sources, .flags = if (damage_audit) &.{ "-std=c11", "-Wall", "-Wextra", "-DREDIWM_DAMAGE_AUDIT" } else &.{ "-std=c11", "-Wall", "-Wextra" } });
    addSceneNodes(module);
    module.addCSourceFiles(.{ .files = &.{ "src/node_surface.c", "src/node_subsurface_tree.c", "src/node_xdg_shell.c" }, .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    module.addCSourceFile(.{ .file = build.path("src/scene_outputs.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    module.addCSourceFile(.{ .file = build.path("src/output_inherit.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    module.addCSourceFiles(.{ .files = &.{ "src/scene_pass.c", "src/scene_pass_sync.c", "src/scene_pass_draw.c", "src/scene_pass_target.c", "src/scene_pass_backdrop.c", "src/scene_pass_ribbon.c", "src/scene_pass_linear.c", "src/scene_pass_color.c", "src/scene_pass_yuv.c" }, .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    module.addCSourceFiles(.{ .files = &scene_output_sources, .flags = if (damage_audit) &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-DREDIWM_DAMAGE_AUDIT" } else &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    module.addCSourceFile(.{ .file = build.path("src/scene_damage.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    module.addCSourceFile(.{ .file = build.path("src/ribbon.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    module.addCSourceFile(.{ .file = build.path("src/glass.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra" } });
    module.addCSourceFile(.{ .file = build.path("src/explicit_sync.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    module.addCSourceFile(.{ .file = build.path("src/switcher_preview.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    @import("protocols.zig").addBackgroundEffect(build, module);
    @import("protocols.zig").addCaptureSdr(build, module);
    module.addCSourceFiles(.{ .files = &.{ "src/extra_protocols.c", "src/surface_feedback.c" }, .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
}

// ui/ and text.zig for the Cairo clients (Files, Images, the share picker):
// bundled fonts and glyphs, and what text.zig and shell_icons.zig link.
// JPEG/PNG codec support for the isolated image worker, and existing
// non-Linux and terminal-specific consumers.
pub fn addThumbCodec(build: *std.Build, module: *std.Build.Module) void {
    module.addIncludePath(build.path("src/files"));
    module.addCSourceFile(.{ .file = build.path("src/files/thumb_codec.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    module.addImport("c_thumb_codec", cHeader(build, module.resolved_target.?, module.optimize.?, build.path("src/files/thumb_codec.h"), &.{}));
    inline for (.{ "libjpeg", "libpng16" }) |lib| module.linkSystemLibrary(lib, .{});
}

// FreeBSD's pictures (src/images/pixbuf.zig). Linux has the isolated worker.
pub fn linkPixbuf(module: *std.Build.Module) void {
    if (module.resolved_target.?.result.os.tag == .linux) return;
    inline for (.{ "gdk-pixbuf-2.0", "gobject-2.0", "glib-2.0" }) |lib| module.linkSystemLibrary(lib, .{});
}

// Whole images through libjpeg, libpng and libwebp (src/wallpaper_codec.c): the
// image worker, the terminals' PNG graphics, and FreeBSD's compositor.
pub fn addWallpaperCodec(build: *std.Build, module: *std.Build.Module) void {
    module.addCSourceFile(.{ .file = build.path("src/wallpaper_codec.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    module.addImport("c_wallpaper_codec", cHeader(build, module.resolved_target.?, module.optimize.?, build.path("src/wallpaper_codec.h"), &.{}));
    inline for (.{ "libjpeg", "libpng16", "libwebp" }) |lib| module.linkSystemLibrary(lib, .{});
}

// Pinned emulator shared by Files and RediTerm.
pub fn addFilesTerminal(build: *std.Build, module: *std.Build.Module, for_tests: bool) void {
    const vterm = build.dependency("vterm", .{});
    module.addIncludePath(vterm.path("include"));
    module.addIncludePath(patchVterm(build, vterm, "screen").dirname());
    module.addIncludePath(vterm.path("src"));
    const vterm_flags = &.{ "-std=c99", "-DNDEBUG" };
    module.addCSourceFiles(.{ .root = vterm.path("src"), .files = &.{ "encoding.c", "keyboard.c", "mouse.c", "parser.c", "unicode.c", "vterm.c" }, .flags = vterm_flags });
    module.addCSourceFile(.{ .file = patchVterm(build, vterm, "state"), .flags = vterm_flags });
    module.addCSourceFile(.{ .file = patchVterm(build, vterm, "pen"), .flags = vterm_flags });
    module.addCSourceFile(.{ .file = build.path("src/files/terminal/screen_reflow.c"), .flags = vterm_flags });
    module.addIncludePath(build.path("src/files/terminal"));
    const flags: []const []const u8 = if (for_tests) &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-DFT_TEST" } else &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" };
    module.addCSourceFile(.{ .file = build.path("src/files/terminal/engine.c"), .flags = flags });
    module.addCSourceFile(.{ .file = build.path("src/files/terminal/engine_sequences.c"), .flags = flags });
    module.addCSourceFile(.{ .file = build.path("src/files/terminal/engine_keys.c"), .flags = flags });
    module.addCSourceFile(.{ .file = build.path("src/files/terminal/sync_output.c"), .flags = flags });
    module.addCSourceFile(.{ .file = build.path("src/files/terminal/links.c"), .flags = flags });
    module.addCSourceFile(.{ .file = build.path("src/files/terminal/graphics.c"), .flags = flags });
    module.addCSourceFile(.{ .file = build.path("src/files/terminal/graphics_decode.c"), .flags = flags });
    module.addCSourceFile(.{ .file = build.path("src/files/terminal/graphics_cell.c"), .flags = flags });
    // PNG placements reuse the wallpaper decoder (premultiplied ARGB32, every PNG variant).
    module.addIncludePath(build.path("src"));
    addWallpaperCodec(build, module);
    const engine = cTranslation(build, module.resolved_target.?, module.optimize.?, build.path("src/files/terminal/engine.h"), &.{});
    if (for_tests) engine.defineCMacro("FT_TEST", "1");
    module.addImport("c_terminal", build.createModule(.{ .root_source_file = engine.getOutput() }));
    module.linkSystemLibrary("util", .{});
}

fn patchVterm(build: *std.Build, dependency: *std.Build.Dependency, comptime stem: []const u8) std.Build.LazyPath {
    const patch = build.addSystemCommand(&.{ "patch", "-s", "-F", "0", "-o" });
    const source = patch.addOutputFileArg(stem ++ ".c");
    patch.addArg("-i");
    patch.addFileArg(build.path("src/files/terminal/" ++ stem ++ ".patch"));
    patch.addFileArg(dependency.path("src/" ++ stem ++ ".c"));
    return source;
}

pub fn addVolumes(build: *std.Build, module: *std.Build.Module, dbus: *std.Build.Module, wayland: *std.Build.Module, platform: *std.Build.Module) void {
    module.addIncludePath(build.path("src/storage"));
    const header = cHeader(build, module.resolved_target.?, module.optimize.?, build.path("src/storage/volumes.h"), &.{});
    module.addImport("c_volumes", header);
    const worker = build.createModule(.{ .root_source_file = build.path("src/storage/volume_bus.zig"), .target = module.resolved_target, .optimize = module.optimize, .link_libc = true });
    worker.addImport("c_volumes", header);
    worker.addImport("dbus", dbus);
    worker.addImport("wayland", wayland);
    worker.addImport("platform", platform);
    worker.addCSourceFile(.{ .file = build.path("src/storage/volumes.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    module.addImport("volume_bus", worker);
    module.linkSystemLibrary("wayland-server", .{});
}

/// Share one locked Cargo build between the host generators and native UI.
pub fn svgLibrary(b: *std.Build, target: std.Build.ResolvedTarget) std.Build.LazyPath {
    const cargo = b.addSystemCommand(&.{ "cargo", "build", "--locked", "--release", "--quiet", "--manifest-path" });
    cargo.addFileArg(b.path("src/svg/Cargo.toml"));
    cargo.addFileInput(b.path("src/svg/Cargo.lock"));
    cargo.addFileInput(b.path("src/svg/lib.rs"));
    cargo.addFileInput(b.path("assets/fonts/Manrope-VariableFont_wght.ttf"));
    cargo.addArg("--target-dir");
    const artifacts = cargo.addOutputDirectoryArg("svg");
    const library = "release/librediwm_svg.a";
    if (target.query.isNative()) return artifacts.path(b, library);
    const triple = switch (target.result.os.tag) {
        .freebsd => b.fmt("{s}-unknown-freebsd", .{@tagName(target.result.cpu.arch)}),
        .linux => b.fmt("{s}-unknown-linux-{s}", .{ @tagName(target.result.cpu.arch), @tagName(target.result.abi) }),
        else => @panic("unsupported SVG target"),
    };
    cargo.addArgs(&.{ "--target", triple });
    return artifacts.path(b, b.pathJoin(&.{ triple, library }));
}

pub fn linkSvg(module: *std.Build.Module, library: std.Build.LazyPath) void {
    module.addObjectFile(library);
    module.linkSystemLibrary("gcc_s", .{}); // Rust panic unwinding.
}

pub fn addShellUi(build: *std.Build, module: *std.Build.Module) void {
    addShellIcons(build, module);
    module.addAnonymousImport("manrope", .{ .root_source_file = build.path("assets/fonts/Manrope-VariableFont_wght.ttf") });
    module.addAnonymousImport("jetbrains_mono_regular", .{ .root_source_file = build.path("assets/fonts/JetBrainsMono-Regular.ttf") });
    module.addAnonymousImport("jetbrains_mono_bold", .{ .root_source_file = build.path("assets/fonts/JetBrainsMono-Bold.ttf") });
    inline for (.{ "cairo", "freetype2", "harfbuzz", "fontconfig" }) |lib| module.linkSystemLibrary(lib, .{});
}

// Bundle shell glyphs so installed binaries never depend on the checkout.
pub fn addShellIcons(build: *std.Build, module: *std.Build.Module) void {
    module.addAnonymousImport("redi-logo", .{ .root_source_file = build.path("assets/redi-logo.svg") });
    module.addAnonymousImport("rediwm-settings-icon", .{ .root_source_file = build.path("assets/icons/rediwm-settings.png") });
    module.addAnonymousImport("rediwm-paint-icon", .{ .root_source_file = build.path("data/rediwm-paint.svg") });
    inline for (.{ "git-branch", "home", "folder", "terminal", "settings", "keyboard", "edit", "mouse", "touchpad", "trackball", "display", "music", "headphones", "wifi", "ethernet", "globe", "bluetooth", "battery", "notification-bell", "notification-bell-muted", "speaker", "speaker-zero", "speaker-low", "speaker-medium", "speaker-high", "speaker-xmark", "power-button", "clock", "hourglass", "stopwatch", "cpu", "ram", "lock", "logout", "restart", "eye", "eye-off", "refresh", "cut", "copy", "paste", "trash-outline", "trash", "trash-full", "view-grid", "view-list", "sort", "filter", "zoom-in", "zoom-out", "rotate", "crop", "undo", "save", "fit", "print", "open", "usb-stick", "drive", "eject", "users", "squares", "divide", "shield", "desktop-canvas", "desktop-tiles", "desktop-scroll", "pin", "pin-off", "sticky-note", "layers", "repeat", "repeat-one", "send", "link", "qr-code", "archive", "picture" }) |name| {
        module.addAnonymousImport("shell-icon-" ++ name, .{ .root_source_file = build.path("assets/icons/" ++ name ++ ".svg") });
    }
}

/// Localize installed metadata from the same reviewed catalog entries as UI.
pub fn localizedData(build: *std.Build, tool: *std.Build.Step.Compile, prefix: []const u8, path: []const u8) std.Build.LazyPath {
    const run = build.addRunArtifact(tool);
    run.setCwd(build.path("."));
    run.addArg("data");
    run.addFileArg(@import("install_paths.zig").configure(build, path, prefix));
    const result = run.addOutputFileArg(std.fs.path.basename(path));
    run.addDirectoryArg(build.path("po"));
    addCatalogInputs(build, run);
    return result;
}

/// Directory arguments alone do not hash their contents. Track every catalog
/// explicitly so edits, review flags and newly added languages invalidate both
/// compiled UI tables and installed desktop/polkit metadata.
pub fn addCatalogInputs(build: *std.Build, run: *std.Build.Step.Run) void {
    build.dependOnDirectoryContents(build.path("po"));
    var dir = build.root.openDir(build.graph.io, "po", .{ .iterate = true }) catch @panic("cannot open po/");
    defer dir.close(build.graph.io);
    var paths: std.ArrayList([]const u8) = .empty;
    var entries = dir.iterate();
    while (entries.next(build.graph.io) catch @panic("cannot read po/")) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.endsWith(u8, entry.name, ".po") or std.mem.eql(u8, entry.name, "rediwm.pot")) paths.append(build.allocator, build.fmt("po/{s}", .{entry.name})) catch @panic("OOM");
    }
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn less(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.less);
    for (paths.items) |path| run.addFileInput(build.path(path));
}

pub fn addSessionAuth(b: *std.Build, module: *std.Build.Module, sysconfdir: []const u8) void {
    module.linkSystemLibrary("pam", .{});
    module.addCSourceFile(.{ .file = b.path("src/session/auth.c"), .flags = &.{ "-std=c11", b.fmt("-DREDIWM_SYSCONFDIR=\"{s}\"", .{sysconfdir}) } });
}
