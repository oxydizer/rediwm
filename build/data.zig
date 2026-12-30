//! Installed data: portals, sessions, polkit policy, wallpapers, cursors and
//! the Plymouth splash themes.

const std = @import("std");
const Context = @import("context.zig").Context;
const support = @import("support.zig");
const localizedData = support.localizedData;

/// Portal and session files, policies, wallpapers and the generated cursor themes.
pub fn add(ctx: Context) void {
    const b = ctx.b;
    const use_llvm = ctx.use_llvm;
    const i18n_tool = ctx.i18n_tool;
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(
        b.path("data/rediwm-portals.conf"),
        .prefix,
        "share/xdg-desktop-portal/rediwm-portals.conf",
    ).step);
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(
        b.path("data/rediwm.portal"),
        .prefix,
        "share/xdg-desktop-portal/portals/rediwm.portal",
    ).step);
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(
        b.path("data/xdg-desktop-portal-wlr.ini"),
        .prefix,
        "share/xdg-desktop-portal-wlr/config",
    ).step);
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(
        localizedData(b, i18n_tool, ctx.layout.prefix, "data/rediwm.desktop"),
        .prefix,
        "share/wayland-sessions/rediwm.desktop",
    ).step);

    b.getInstallStep().dependOn(&b.addInstallFileWithDir(localizedData(b, i18n_tool, ctx.layout.prefix, "data/org.rediwm.accounts.policy"), .prefix, "share/polkit-1/actions/org.rediwm.accounts.policy").step);
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(localizedData(b, i18n_tool, ctx.layout.prefix, "data/rediwm-release-safe.desktop"), .prefix, "share/wayland-sessions/rediwm-release-safe.desktop").step);

    inline for (.{ "rediwm-dm.conf", "rediwm-dm.service" }) |name| {
        const configured = @import("install_paths.zig").configure(b, "data/" ++ name, ctx.layout.prefix);
        b.getInstallStep().dependOn(&b.addInstallFileWithDir(configured, .prefix, "share/rediwm/" ++ name).step);
    }

    wallpapers(b);

    cursors(ctx);

    // Plymouth splash themes, one per shipped theme with relief, rendered
    // from its colors (plans/greeter-handover.md, "After stage 5").
    const splashgen = b.addExecutable(.{
        .name = "rediwm-splashgen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/splash_theme_gen.zig"),
            .target = b.graph.host,
            .optimize = .safe,
            .link_libc = true,
        }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    support.linkSvg(splashgen.root_module, ctx.host_svg);
    splashgen.root_module.linkSystemLibrary("cairo", .{});
    splashgen.root_module.addImport("c_gfx", support.cHeader(b, b.graph.host, .safe, b.path("src/c/gfx.h"), &support.gfx_libs));
    const splashgen_run = b.addRunArtifact(splashgen);
    splashgen_run.addDirectoryArg(b.path("assets/themes"));
    splashgen_run.addFileArg(b.path("assets/redi-logo.svg"));
    splashgen_run.addFileArg(b.path("data/plymouth/rediwm.script.in"));
    const splash_themes = splashgen_run.addOutputDirectoryArg("plymouth-themes");
    // Plymouth's datadir, not rediwm's prefix: scripts/install-session-root.sh
    // installs them there.
    splashgen_run.addArg("/usr/share/plymouth/themes");
    b.installDirectory(.{
        .source_dir = splash_themes,
        .install_dir = .prefix,
        .install_subdir = "share/plymouth/themes",
    });
}

/// Data usable by the native compositor, with no Classic session or DM.
pub fn addNativePackage(ctx: Context) void {
    const b = ctx.b;
    const paths = @import("install_paths.zig");
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("data/rediwm-clint-portals.conf"), .prefix, "share/xdg-desktop-portal/rediwm-portals.conf").step);
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("data/rediwm.portal"), .prefix, "share/xdg-desktop-portal/portals/rediwm.portal").step);
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(paths.configure(b, "data/rediwm-clint-experimental.desktop", ctx.layout.prefix), .prefix, "share/wayland-sessions/rediwm-clint-experimental.desktop").step);
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(paths.configure(b, "data/rediwm-clint-login.sh", ctx.layout.prefix), .bin, "rediwm-clint-login").step);
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("src/emoji/UNICODE-LICENSE.txt"), .prefix, "share/licenses/rediwm/UNICODE-LICENSE.txt").step);
    cursors(ctx);
}

fn cursors(ctx: Context) void {
    const b = ctx.b;
    const use_llvm = ctx.use_llvm;
    // Xcursor themes rendered from the vendored phinger-cursors SVGs. They
    // land in share/icons next to the binaries; the compositor adds that
    // directory to XCURSOR_PATH for itself and its children.
    const cursorgen = b.addExecutable(.{
        .name = "rediwm-cursorgen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cursor_theme_gen.zig"),
            .target = b.graph.host,
            .optimize = .safe,
            .link_libc = true,
        }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    support.linkSvg(cursorgen.root_module, ctx.host_svg);
    cursorgen.root_module.addImport("c", support.cHeader(b, b.graph.host, .safe, b.path("src/c/libc.h"), &.{}));
    const cursorgen_run = b.addRunArtifact(cursorgen);
    cursorgen_run.addDirectoryArg(b.path("assets/cursors"));
    const cursor_themes = cursorgen_run.addOutputDirectoryArg("icons");
    // Optimize in private staging, then publish complete themes. The original
    // qualified archive remains unchanged.
    const install_cursors = b.addSystemCommand(&.{"python3"});
    install_cursors.addFileArg(b.path("tools/install_cursor_themes.py"));
    install_cursors.addDirectoryArg(cursor_themes);
    install_cursors.addFileArg(b.path("assets/neumorph/themes.tar.xz"));
    install_cursors.addDirectoryArg(support.installed(.prefix, "share/icons"));
    b.getInstallStep().dependOn(&install_cursors.step);
}

pub fn wallpapers(b: *std.Build) void {
    b.getInstallStep().dependOn(wallpaperInstall(b));
}

pub fn wallpaperInstall(b: *std.Build) *std.Build.Step {
    // Wallpapers, found at runtime through share/rediwm/wallpapers next to
    // the binaries (wallpapers.zig); `[compositor] wallpaper` picks one.
    return &b.addInstallDirectory(.{
        .source_dir = b.path("assets/wallpapers"),
        .install_dir = .prefix,
        .install_subdir = "share/rediwm/wallpapers",
    }).step;
}
