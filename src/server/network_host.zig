//! Default compositor adapter for the independent NetworkManager client.
const Server = @import("../Server.zig");
const network = @import("../network/manager.zig");
const Presence = @import("config").taskbar_items.Presence;

pub fn create(server: *Server) !*network.Manager {
    return network.Manager.create(.{
        .loop = server.wl_server.getEventLoop(),
        .env = server.environ,
        .context = server,
        .presenceChanged = presenceChanged,
        .offlineChanged = offlineChanged,
        .refresh = refresh,
        .interested = interested,
    });
}

fn host(ctx: *anyopaque) *Server {
    return @ptrCast(@alignCast(ctx));
}

fn presenceChanged(ctx: *anyopaque, presence: Presence) void {
    const server = host(ctx);
    var iterator = server.outputs.iterator(.forward);
    while (iterator.next()) |output| if (output.taskbar) |bar| bar.applyNetworkPresence(presence);
    // Settings lists the resolved taskbar items.
    if (server.input.open_control_center) |cc| cc.refresh();
}

fn offlineChanged(ctx: *anyopaque, offline: bool) void {
    var iterator = host(ctx).outputs.iterator(.forward);
    while (iterator.next()) |output| if (output.taskbar) |bar| bar.applyNetwork(offline);
}

fn refresh(ctx: *anyopaque) void {
    const server = host(ctx);
    if (server.input.open_wifi) |popup| popup.changed();
    if (server.input.open_control_center) |cc| if (cc.showingPage(.network)) cc.refresh();
}

fn interested(ctx: *anyopaque) bool {
    const server = host(ctx);
    return server.input.open_wifi != null or if (server.input.open_control_center) |cc| cc.showingPage(.network) else false;
}
