//! Server Xwayland scale: configured, computed and pending.

const std = @import("std");
const Server = @import("../Server.zig");

pub fn configuredXwaylandNativeScaling(server: *Server) bool {
    return server.config.compositor.xwayland_native_scaling or server.config.compositor.xwayland_scale != 0;
}

pub fn computeXwaylandScale(server: *Server) f64 {
    const config = &server.config.compositor;
    var highest: f64 = 1;
    var have_output = false;
    var iterator = server.outputs.iterator(.forward);
    while (iterator.next()) |output| {
        if (output.isLogicallyEnabled() and output.wlr_output.enabled) {
            have_output = true;
            highest = @max(highest, output.wlr_output.scale);
        }
    }
    if (!have_output) highest = server.scale_override orelse 1;
    return @import("../xwayland_scale.zig").renderFactor(config.xwayland_scale, config.xwayland_native_scaling, highest);
}

pub fn xwaylandScale(server: *Server) f64 {
    if (server.xwayland) |xwayland| return xwayland.scale;
    return server.computeXwaylandScale();
}

pub fn xwaylandScalePending(server: *Server) ?f64 {
    const xwayland = server.xwayland orelse return null;
    const desired = server.computeXwaylandScale();
    if (desired != xwayland.scale or server.configuredXwaylandNativeScaling() != xwayland.native_scaling) return desired;
    return null;
}
