//! Fixture-only metadata for compositor-owned UI rasters. Pixel bytes stay
//! in the scene buffer. There is no native server-side titlebar.
const std = @import("std");
const c = @import("native_scene");
const p = @import("ipc/protocol.zig");
const Host = @import("native_desktop.zig").Host;

const Leaf = enum { titlebar, taskbar, start_menu, power_menu };

pub fn dump(context: *anyopaque, action: p.Action) !p.Response {
    const host = Host.from(context);
    if (!@import("native_test_screenshot.zig").enabled(host)) return error.PermissionDenied;
    _ = try @import("native_ipc.zig").epoch(host);
    const args = action.dump_buffer;
    const leaf = std.meta.stringToEnum(Leaf, args.target) orelse return error.UnknownTarget;
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    if (leaf == .titlebar) {
        const id = args.window_id orelse return .{ .err = "InvalidRequest: titlebar requires window_id" };
        if (!knownWindow(scene, id)) return error.UnknownWindow;
        return error.WindowHasNoServerDecorations;
    }
    const menu = host.bar.activeMenu();
    if (leaf == .start_menu and menu != .start) return error.StartMenuNotOpen;
    if (leaf == .power_menu and menu != .power_menu) return error.PowerMenuNotOpen;
    // A changed live menu model must not label the previously attached raster.
    if (leaf != .taskbar and host.bar.dirty) return error.Busy;
    const raster = @import("native_shell.zig").visibleUiRaster(scene, if (leaf == .taskbar) .taskbar else .menu, args.output) catch |err| return switch (err) {
        error.NoOutput => error.NoOutput,
        error.BufferNotAttached => error.BufferNotAttached,
        error.Unsupported => error.Unsupported,
        error.WrongOutput, error.Hidden => if (leaf == .taskbar) error.NoTaskbar else if (leaf == .start_menu) error.StartMenuNotOpen else error.PowerMenuNotOpen,
        else => error.Unavailable,
    };
    return .{ .ok = .{ .dump_buffer = .{
        .target = args.target,
        .width = raster.width,
        .height = raster.height,
        .stride = raster.stride,
        .format = "argb8888",
        .scale = raster.scale,
        .premultiplied = true,
        .data = null,
    } } };
}

fn knownWindow(scene: *c.struct_server, id: u64) bool {
    var it = @import("native_resource.zig").Surfaces.init(&scene.surfaces);
    while (it.next()) |surface| {
        if (surface.map_id == id and @import("native_seat_windows.zig").presentAny(surface)) return true;
    }
    return false;
}
