//! What build.zig's parts share: the build, its options and the modules every
//! artifact is assembled from.

const std = @import("std");
const CHeaders = @import("support.zig").CHeaders;

pub const Context = struct {
    vulkan: bool,
    shader_headers: std.Build.LazyPath,
    b: *std.Build,
    layout: @import("install_paths.zig").Layout,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    use_llvm: bool,
    transfers: bool,
    /// Which torrent helper is built: the one that ships, or its replacement.
    transfers_impl: enum { cpp, zig },
    login_session: bool,
    display_manager: bool,
    wlroots_prefix: ?[]const u8,
    host_svg: std.Build.LazyPath,
    target_svg: std.Build.LazyPath,
    i18n_tool: *std.Build.Step.Compile,
    wayland: *std.Build.Module,
    xkbcommon: *std.Build.Module,
    pixman: *std.Build.Module,
    wlroots: *std.Build.Module,
    i18n_mod: *std.Build.Module,
    ui_mod: *std.Build.Module,
    app_kit_mod: *std.Build.Module,
    dbus_mod: *std.Build.Module,
    platform_mod: *std.Build.Module,
    config_mod: *std.Build.Module,
    protocol_mod: *std.Build.Module,
    key_file_mod: *std.Build.Module,
    c: CHeaders,
};
