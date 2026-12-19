//! Opt-in nested desktop. The production App owns the model and painting.
//! The native server owns the display, event sources and scene node.
const std = @import("std");
const c = @import("c_gfx");
const native = @import("c_native");
const ui = @import("ui");
const settings = @import("app_kit").settings;
const desktop = @import("desktop/app.zig");
const watcher = @import("desktop/watcher.zig");
const a = std.heap.c_allocator;
pub const gpa = @import("memory").gpa;

comptime {
    _ = @import("native_headless.zig").frame_time_ms;
    _ = @import("native_headless.zig").frame_time_ns;
    _ = @import("native_headless.zig").native_wake_fd;
}

const Host = struct {
    io: std.Io,
    env: std.process.Environ,
    socket: []const u8,
    app: ?desktop.App = null,

    fn from(context: ?*anyopaque) *Host {
        return @ptrCast(@alignCast(context.?));
    }

    fn init(self: *Host) !void {
        @import("i18n").init(self.env);
        settings.loadTheme(a, self.io, self.env);
        var child_env = try self.env.createMap(a);
        errdefer child_env.deinit();
        try @import("child_env.zig").apply(&child_env, .{
            .wayland_display = self.socket,
            .app_scopes = false,
        });
        _ = child_env.swapRemove("REDIWM_SOCKET");
        const worker = try watcher.Worker.init(self.io, self.env, child_env);
        self.app = .{ .worker = worker };
    }

    fn start(context: ?*anyopaque) callconv(.c) c_int {
        const self = from(context);
        self.init() catch |err| {
            std.log.err("starting native desktop: {s}", .{@errorName(err)});
            return -1;
        };
        return self.app.?.worker.wake_main;
    }

    fn step(context: ?*anyopaque, width: c_int, height: c_int, wake: bool, delay: [*c]c_int) callconv(.c) bool {
        const app = &from(context).app.?;
        if (wake) watcher.Worker.drain(app.worker.wake_main);
        if (app.geometry.w != width or app.geometry.h != height) app.resize(width, height);
        const revision = app.wallpaper_revision;
        app.sync();
        if (revision != app.wallpaper_revision) app.invalidate();
        const active = app.tick();
        const now = desktop.nowMs();
        const next = app.nextDeadline(now);
        delay.* = if (active) 16 else if (next) |at| @intCast(std.math.clamp(at - now, 1, 60000)) else 0;
        return app.dirty;
    }

    fn paint(context: ?*anyopaque, pixels: [*c]u32) callconv(.c) bool {
        const app = &from(context).app.?;
        const width = app.geometry.w;
        const height = app.geometry.h;
        const surface = c.cairo_image_surface_create_for_data(@ptrCast(pixels), c.CAIRO_FORMAT_ARGB32, width, height, width * 4) orelse return false;
        defer c.cairo_surface_destroy(surface);
        const cr = c.cairo_create(surface) orelse return false;
        defer c.cairo_destroy(cr);
        app.paint(cr, &.{ .full = true });
        c.cairo_surface_flush(surface);
        if (c.cairo_status(cr) != c.CAIRO_STATUS_SUCCESS or c.cairo_surface_status(surface) != c.CAIRO_STATUS_SUCCESS) return false;
        app.presented();
        return true;
    }

    fn motion(context: ?*anyopaque, x: f64, y: f64, inside: bool) callconv(.c) void {
        const app = &from(context).app.?;
        if (inside) app.motion(x, y) else app.leave();
    }

    fn deinit(self: *Host) void {
        if (self.app) |*app| {
            const worker = app.worker;
            app.deinit();
            worker.deinit();
        }
        watcher.deinitIcons();
        @import("icon_cache.zig").deinit();
        settings.deinitTheme();
        ui.shell_icons.deinit();
        ui.text.deinit();
        if (@import("memory").deinit()) std.log.err("native desktop memory leaks reported above", .{});
    }
};

pub fn main(init: std.process.Init) u8 {
    const args = init.minimal.args.vector;
    if (args.len != 3) {
        std.debug.print("usage: rediwm-native-desktop PARENT native-NAME\n", .{});
        return 2;
    }
    if (std.c.getuid() == 0 or std.c.geteuid() == 0) return 1;
    var host = Host{ .io = init.io, .env = init.minimal.environ, .socket = std.mem.span(args[2]) };
    defer host.deinit();
    const callbacks = native.struct_desktop_host{
        .context = &host,
        .start = Host.start,
        .step = Host.step,
        .paint = Host.paint,
        .motion = Host.motion,
    };
    return @intCast(native.run_nested(args[1], args[2], &callbacks));
}
