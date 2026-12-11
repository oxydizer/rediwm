//! The login supervisor watches the first Vulkan presentation independently
//! of environment publication. A wedged driver can block the Wayland loop.
const std = @import("std");

pub const wait_packet = "frame-pending";
pub const cancel_packet = "frame-idle";
pub const frame_timeout_ms = 6000;

vulkan: bool = false,
lost: bool = false,
ready: bool = false,
frame_deadline: ?i64 = null,

pub fn report(self: *@This(), packet: []const u8) bool {
    if (std.mem.eql(u8, packet, "renderer-vulkan")) {
        self.vulkan = true;
    } else if (std.mem.eql(u8, packet, "renderer-gles2")) {
        self.vulkan = false;
        self.frame_deadline = null;
    } else if (std.mem.eql(u8, packet, "renderer-lost")) {
        self.lost = true;
    } else if (std.mem.eql(u8, packet, wait_packet)) {
        if (self.vulkan and self.frame_deadline == null)
            self.frame_deadline = @import("login_sys.zig").monotonicMs() + frame_timeout_ms;
    } else if (std.mem.eql(u8, packet, cancel_packet)) {
        self.frame_deadline = null;
    } else return false;
    return true;
}
