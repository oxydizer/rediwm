//! Compositor services exposed to the desktop on the Wayland thread.
const std = @import("std");
const Desktop = @import("embedded.zig").Desktop;
const host_mod = @import("host.zig");
const clipboard = @import("../clipboard.zig");
const log = std.log.scoped(.desktop);
const a = std.heap.c_allocator;

fn from(ctx: ?*anyopaque) *Desktop {
    return @ptrCast(@alignCast(ctx.?));
}

pub const vtable: host_mod.Host.VTable = .{
    .propertiesExecutor = struct {
        fn f(ctx: ?*anyopaque) anyerror!*@import("properties_executor.zig").Executor {
            return from(ctx).ensurePropertiesExecutor();
        }
    }.f,
    .keyboard = struct {
        fn f(ctx: ?*anyopaque, wanted: bool) void {
            from(ctx).setKeyboardFocus(wanted);
        }
    }.f,
    .cursor = struct {
        fn f(ctx: ?*anyopaque, cursor: host_mod.Cursor) void {
            const self = from(ctx);
            self.cursor = cursor;
            self.applyCursor();
        }
    }.f,
    .publishSelection = struct {
        fn f(ctx: ?*anyopaque, paths: []const []const u8, cut: bool) void {
            const uris = @import("dnd.zig").uriList(a, paths) catch |err| {
                log.warn("desktop clipboard: {}", .{err});
                return;
            };
            defer a.free(uris);
            clipboard.copyFiles(from(ctx).server, uris, cut) catch |err| log.warn("desktop clipboard: {}", .{err});
        }
    }.f,
    .paste = struct {
        fn f(ctx: ?*anyopaque, dir: []const u8) host_mod.Paste {
            return from(ctx).paste(dir);
        }
    }.f,
    .bottomExclusion = struct {
        fn f(ctx: ?*anyopaque) ?i32 {
            return from(ctx).bottomExclusion();
        }
    }.f,
    .openWarm = struct {
        fn f(ctx: ?*anyopaque, path: []const u8, exec: []const u8) bool {
            const server = from(ctx).server;
            return server.warm_apps.desktopOpen(server, std.fs.path.basename(path), exec);
        }
    }.f,
    .newestWindow = struct {
        fn f(ctx: ?*anyopaque) u64 {
            var newest: u64 = 0;
            var iterator = from(ctx).server.world.toplevels.iterator(.forward);
            while (iterator.next()) |toplevel| newest = @max(newest, toplevel.id);
            return newest;
        }
    }.f,
    .windowAppeared = struct {
        fn f(ctx: ?*anyopaque, pid: i32, app_id: []const u8, after_id: u64) bool {
            var iterator = from(ctx).server.world.toplevels.iterator(.forward);
            while (iterator.next()) |toplevel| {
                if (toplevel.id <= after_id) continue;
                if (pid != 0 and toplevel.clientPid() == pid) return true;
                if (app_id.len > 0 and std.ascii.eqlIgnoreCase(toplevel.appId(), app_id)) return true;
            }
            return false;
        }
    }.f,
    .openDesktopSettings = struct {
        fn f(ctx: ?*anyopaque) anyerror!void {
            const server = from(ctx).server;
            const output = server.getDefaultOutput() orelse return;
            output.toggleControlCenter();
            if (server.input.open_control_center) |cc| cc.selectPage(.desktop);
        }
    }.f,
    .openAppearance = struct {
        fn f(ctx: ?*anyopaque) anyerror!void {
            from(ctx).server.openAppearance();
        }
    }.f,
};
