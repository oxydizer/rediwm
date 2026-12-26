//! Default compositor power-profile service adapter.
const Server = @import("../Server.zig");
const profiles = @import("../power_profiles.zig");

pub fn create(server: *Server) !*profiles.Manager {
    return profiles.Manager.create(.{
        .loop = server.wl_server.getEventLoop(),
        .env = server.environ,
        .context = server,
        .manual = manual,
        .refresh = refresh,
        .failed = failed,
        .ready = ready,
        .confirmed = confirmed,
        .announce = announce,
    }, @import("../main.zig").gpa);
}

fn host(context: *anyopaque) *Server {
    return @ptrCast(@alignCast(context));
}

fn manual(context: *anyopaque) void {
    host(context).power_policy.manualMode();
}

fn refresh(context: *anyopaque) void {
    const server = host(context);
    server.power_policy.refreshSettings();
    if (server.input.open_battery) |popup| popup.refresh();
}

fn failed(context: *anyopaque, message: []const u8) void {
    host(context).power_policy.failed(message);
}

fn ready(context: *anyopaque) void {
    host(context).power_policy.serviceReady();
}

fn confirmed(context: *anyopaque, profile: profiles.Profile) void {
    host(context).power_policy.confirmedMode(profile);
}

fn announce(context: *anyopaque, profile: profiles.Profile) void {
    @import("../osd.zig").show(host(context), .{ .kind = .power_profile, .profile = profile });
}
