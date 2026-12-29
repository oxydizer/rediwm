//! Classic's event sounds: what the shared service (`event_sounds.zig`) needs
//! from the compositor, and the two IPC commands.
const std = @import("std");
const Server = @import("../Server.zig");
const Client = @import("../ipc/server.zig").Client;
const protocol = @import("../ipc/protocol.zig");
const catalog = @import("sound_catalog.zig");
const Service = @import("event_sounds.zig");
const save_jobs = @import("../config_runtime/save_jobs.zig");

pub fn start(server: *Server) !void {
    try server.sounds.start(server.io, server.environ, server.wl_server.getEventLoop(), .{
        .context = server,
        .prefs = prefs,
        .automatic = automatic,
        .blocked = blocked,
    });
}

fn from(context: *anyopaque) *Server {
    return @ptrCast(@alignCast(context));
}

fn prefs(context: *anyopaque) catalog.Prefs {
    const server = from(context);
    return .of(&server.config.compositor, @import("i18n").chosen(server.config.region.language, server.environ));
}

fn automatic(context: *anyopaque) bool {
    return from(context).config.compositor.automatic_sounds;
}

fn blocked(context: *anyopaque) bool {
    const server = from(context);
    return server.greeter_mode or server.locker != null or server.polkit_dialog != null or server.shutting_down or server.restart_requested;
}

/// The default output changed, or something else did: called for every
/// message from the sound server.
pub fn audioChanged(server: *Server) void {
    const state = @import("../hardware_keys.zig").audioState(server, false);
    server.sounds.volumeConfirmed(if (state) |found| found.level else null, if (state) |found| found.active else false);
}

pub fn batteryChanged(server: *Server, state: @import("../taskbar/battery.zig").State, warned: bool) void {
    if (state.valid) server.sounds.powerChanged(state.present, state.external_power, warned);
}

pub const Request = union(enum) { inspect, play: []const u8, preview: []const u8 };

/// Answered later, from the worker's result.
pub fn request(server: *Server, client: ?*Client, id: ?protocol.RequestId, wanted: Request) protocol.Response {
    const caller = client orelse return .{ .err = "ClientRequired" };
    const reply: Service.Reply = .{ .context = server, .client = caller.id, .request = id, .send = answer };
    (switch (wanted) {
        .inspect => server.sounds.inspect(reply),
        .play => |name| server.sounds.play(name, reply),
        .preview => |name| server.sounds.preview(name, reply),
    }) catch |err| return .{ .err = @errorName(err) };
    return .{ .ok = .async_pending };
}

fn answer(context: *anyopaque, client: u64, id: ?protocol.RequestId, response: protocol.Response) void {
    save_jobs.sendResponse(from(context), .{ .client_id = client, .request_id = id }, response);
}
