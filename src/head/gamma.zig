//! An external ramp temporarily owns the output's hardware LUT. Both it
//! and Night Light are tested and committed by Head.commitFrameState.
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const Head = @import("../Head.zig");
pub const Event = wlr.gamma_control.Manager.SetGamma;

pub fn init(server: *Server) !void {
    const manager = wlr.gamma_control.Manager.create(server.wl_server) orelse return error.OutOfMemory;
    manager.events.set_gamma.add(&server.set_gamma);
}

pub fn changed(_: *wl.Listener(*Event), event: *Event) void {
    const head = (Output.fromWlr(event.output) orelse {
        if (event.control) |control| control.fail();
        return;
    }).head;
    const color = &head.color;
    if (event.control) |control| {
        // A ramp is written for an SDR signal.
        if (@import("hdr.zig").signal(head)) {
            control.fail();
            return;
        }
        const transform = control.getTransform() orelse {
            control.fail();
            return;
        };
        color.replaceTransform(transform);
        color.external = control;
        color.key = null;
        color.pending = true;
        color.consecutive_failures = 0;
        head.wlr_output.scheduleFrame();
    } else if (color.external != null) {
        color.external = null;
        color.pending = false;
        // Keep the previous transform until retargetOutput replaces it,
        // including an explicit reset when the local settings are neutral.
        refresh(head);
    }
}

/// Reapply the active owner's ramp after a modeset or output wake.
pub fn refresh(head: *Head) void {
    head.color.key = null;
    if (head.color.external != null) {
        head.color.pending = true;
        head.wlr_output.scheduleFrame();
    } else {
        head.server.night_light.retargetOutput(head);
    }
}
