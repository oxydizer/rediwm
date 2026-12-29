//! What build.zig's parts share: the build, its options and the modules every
//! artifact is assembled from.

const std = @import("std");
const CHeaders = @import("support.zig").CHeaders;

pub const CompositorTests = struct {
    wlroots: *std.Build.Module,
    protocol_mod: *std.Build.Module,
    vulkan: bool,
    shader_headers: std.Build.LazyPath,
};

pub const Context = struct {
    b: *std.Build,
    layout: @import("install_paths.zig").Layout,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    use_llvm: bool,
    transfers: bool,
    login_session: bool,
    display_manager: bool,
    wlroots_prefix: ?[]const u8,
    host_svg: std.Build.LazyPath,
    target_svg: std.Build.LazyPath,
    i18n_tool: *std.Build.Step.Compile,
    wayland: *std.Build.Module,
    xkbcommon: *std.Build.Module,
    pixman: *std.Build.Module,
    i18n_mod: *std.Build.Module,
    ui_mod: *std.Build.Module,
    app_kit_mod: *std.Build.Module,
    dbus_mod: *std.Build.Module,
    platform_mod: *std.Build.Module,
    config_mod: *std.Build.Module,
    memory_mod: *std.Build.Module,
    desktop_model: *std.Build.Module,
    trace_mod: *std.Build.Module,
    key_file_mod: *std.Build.Module,
    c: CHeaders,

    pub fn commonImports(ctx: Context, module: *std.Build.Module) void {
        module.addImport("install_paths", ctx.layout.options);
        module.addImport("trace", ctx.trace_mod);
        module.addImport("ui", ctx.ui_mod);
        module.addImport("i18n", ctx.i18n_mod);
        module.addImport("config", ctx.config_mod);
        module.addImport("memory", ctx.memory_mod);
        module.addImport("desktop_model", ctx.desktop_model);
        module.addImport("platform", ctx.platform_mod);
        module.addImport("c", ctx.c.libc);
        module.addImport("c_gfx", ctx.c.gfx);
    }

    pub fn appImports(ctx: Context, module: *std.Build.Module) void {
        module.addImport("app_kit", ctx.app_kit_mod);
        // Hosts also rasterize app-specific content through their own C imports.
        inline for (.{ "cairo", "freetype2", "harfbuzz", "fontconfig" }) |lib| module.linkSystemLibrary(lib, .{});
        ctx.commonImports(module);
    }

    pub fn clockImports(ctx: Context, module: *std.Build.Module) void {
        module.addImport("dbus", ctx.dbus_mod);
        module.linkSystemLibrary("wayland-server", .{});
    }
};
