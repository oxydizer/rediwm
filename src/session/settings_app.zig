//! The compositor's side of the Settings window, which is the separate
//! program `rediwm-settings`: opens, finds and closes it, and shows the
//! first-run welcome. The window is an ordinary client.
const std = @import("std");
const i18n = @import("i18n");
const platform = @import("platform");
const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const Toplevel = @import("../Toplevel.zig");
const save_jobs = @import("../config_runtime/save_jobs.zig");
const actions = @import("../config_runtime/actions.zig");
pub const Page = @import("../ipc/protocol_settings.zig").Page;
const gpa = @import("../main.zig").gpa;

pub const app_id = @import("settings_ids.zig").settings;
pub const welcome_app_id = @import("settings_ids.zig").welcome;
const desktop_id = app_id ++ ".desktop";

pub const View = union(enum) {
    /// The page that is open, or the first one.
    any,
    page: Page,
    /// A hybrid zone's wallpaper, by its workspace slot.
    zone: u8,
    welcome,
};

pub fn window(server: *Server) ?*Toplevel {
    var iterator = server.world.toplevels.iterator(.forward);
    while (iterator.next()) |top| if (top.in_world and !top.closing and isOurs(top)) return top;
    return null;
}

pub fn isOurs(top: *const Toplevel) bool {
    const id = top.appId();
    return std.mem.eql(u8, id, app_id) or std.mem.eql(u8, id, welcome_app_id);
}

/// Shows Settings: the open window comes to the front (wherever it is, with
/// its size kept) and turns to `view`; otherwise it starts.
pub fn open(output: *Output, view: View) void {
    const server = output.server;
    if (server.greeter_mode or server.locker != null or server.polkit_dialog != null) return;
    if (server.input.open_wifi) |popup| popup.output.closeWifi();
    if (server.input.open_transfers) |popup| popup.output.closeTransfers();
    if (server.input.open_battery) |popup| popup.output.closeBattery();
    if (server.input.open_calendar) |calendar| calendar.output.closeCalendar();
    if (output.start_menu != null) output.closeStartMenu();
    if (output.power_menu != null) output.closePowerMenu();
    server.scheduleFrames();
    if (window(server)) |top| {
        if (top.minimized) top.restore() else server.world.focus(top);
        server.world.navigateTo(top, output);
        if (view == .any) return;
    } else if (view == .any and server.launch_feedback.pendingDesktop(desktop_id)) return;

    var number: [3]u8 = undefined;
    var path: [platform.exe.max_path]u8 = undefined;
    const program = platform.exe.siblingOrName(&path, app_id);
    // A second instance hands its page to the first and exits.
    const pid = actions.spawnApp(server, app_id, switch (view) {
        .any => &.{program},
        .page => |page| &.{ program, "--page", @tagName(page) },
        .zone => |id| &.{ program, "--zone", std.fmt.bufPrint(&number, "{d}", .{id}) catch unreachable },
        .welcome => &.{ program, "--welcome" },
    }) orelse {
        if (server.notifications) |manager| _ = manager.postNotification(i18n.tr("RediWM Settings"), 0, "preferences-system", i18n.tr("Could not start Settings."), "", &.{}, 1, false, false, 0, "", null) catch {};
        return;
    };
    if (window(server) == null) server.launch_feedback.begin(.{ .pid = pid, .desktop_id = desktop_id });
}

pub fn close(server: *Server) void {
    if (window(server)) |top| top.sendClose();
}

/// Whether the shortcut recorder of Settings has the keyboard: only then does
/// that window inhibit shortcuts.
pub fn recordsShortcuts(server: *Server) bool {
    if (!server.input.shortcuts_inhibit.inhibiting()) return false;
    const surface = server.input.seat.keyboard_state.focused_surface orelse return false;
    return isOurs(Toplevel.fromSurface(server, surface) orelse return false);
}

/// Headless compositors have no interactive first launch. Never reads or
/// writes user state in the greeter.
pub fn welcomeOnce(server: *Server) void {
    if (server.greeter_mode or server.locker != null) return;
    const output = server.getDefaultOutput() orelse return;
    if (!output.wlr_output.isDrm() and !output.wlr_output.isWl()) return;
    const dir = (@import("../window_sizes.zig").resolveStateDir(gpa, server.environ) catch return) orelse return;
    defer gpa.free(dir);
    const path = std.fmt.allocPrint(gpa, "{s}/welcome-shown", .{dir}) catch return;
    defer gpa.free(path);
    if (std.Io.Dir.cwd().openFile(server.io, path, .{})) |file| {
        file.close(server.io);
        return;
    } else |err| {
        if (err != error.FileNotFound) return;
    }
    open(output, .welcome);
    // Record presentation, so closing the window also counts as seeing it.
    save_jobs.queue(server, rememberPresentation, .{dir}, .{ .path = path }) catch |err|
        std.log.warn("could not queue welcome state: {}", .{err});
}

fn rememberPresentation(_: std.mem.Allocator, io: std.Io, path: []const u8, dir: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, dir);
    const file = std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true }) catch |err| switch (err) {
        error.PathAlreadyExists => return,
        else => return err,
    };
    file.close(io);
}
