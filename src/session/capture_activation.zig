//! Session-local activation for xdg-desktop-portal-wlr. Keep the system
//! service intact. The login supervisor reloads the user bus after publishing
//! both Wayland names, before releasing compositor autostart.
const std = @import("std");

const bus_name = "org.freedesktop.impl.portal.desktop.wlr";
const backend_name = "xdg-desktop-portal-wlr";

pub fn install(a: std.mem.Allocator, io: std.Io, environ: std.process.Environ) !void {
    const runtime = environ.getPosix("XDG_RUNTIME_DIR") orelse return error.NoRuntimeDir;
    if (!std.fs.path.isAbsolute(runtime)) return error.NoRuntimeDir;
    const backend = backendPath(io) orelse return;
    const bin = try std.process.executableDirPathAlloc(io, a);
    defer a.free(bin);
    const picker = try std.fs.path.join(a, &.{ bin, "rediwm-share-picker" });
    defer a.free(picker);
    const data = try service(a, picker, backend);
    defer a.free(data);
    const dir = try std.fs.path.join(a, &.{ runtime, "dbus-1", "services" });
    defer a.free(dir);
    const path = try std.fs.path.join(a, &.{ dir, bus_name ++ ".service" });
    defer a.free(path);
    try std.Io.Dir.cwd().createDirPath(io, dir);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data, .flags = .{ .exclusive = true } }) catch |err| switch (err) {
        error.PathAlreadyExists => {}, // A previous compositor or a user override.
        else => return err,
    };
}

fn backendPath(io: std.Io) ?[]const u8 {
    inline for (.{ "/usr/lib", "/usr/libexec", "/usr/local/libexec", "/usr/local/lib", "/usr/bin", "/usr/local/bin" }) |dir| {
        const path = dir ++ "/" ++ backend_name;
        if (std.Io.Dir.accessAbsolute(io, path, .{ .execute = true })) |_| return path else |_| {}
    }
    return null;
}

fn service(a: std.mem.Allocator, picker: []const u8, backend: []const u8) ![]u8 {
    if (std.mem.indexOfAny(u8, picker, "\"\\\r\n") != null) return error.UnsupportedExecutablePath;
    return std.fmt.allocPrint(a,
        \\[D-BUS Service]
        \\Name={s}
        \\Exec="{s}" --portal-backend "{s}"
        \\
    , .{ bus_name, picker, backend });
}
