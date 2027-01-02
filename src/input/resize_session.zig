const Toplevel = @import("../Toplevel.zig");
const Output = @import("../Output.zig");
const resize = @import("../resize.zig");
const wlr = @import("wlroots");

/// The other half of a manually tiled pair being resized together.
pub const ResizePeerSession = struct {
    toplevel: *Toplevel,
    snapshot: resize.ResizeSnapshot,
    latest_desired_size: resize.ClientSize,
    dirty: bool = false,
    outstanding_configure: Toplevel.ConfigureWait = .none,
    last_sent_width: i32 = 0,
    last_sent_height: i32 = 0,
};

pub const ResizeSession = struct {
    toplevel: *Toplevel,
    generation: u64,
    initiating_device: ?*wlr.InputDevice,
    initiating_button: u32,
    edges: resize.Edges,
    snapshot: resize.ResizeSnapshot,
    latest_desired_size: resize.ClientSize,
    peer: ?ResizePeerSession = null,
    dirty: bool = false,
    pacing_output: ?*Output = null,
    outstanding_configure: Toplevel.ConfigureWait = .none,
    last_sent_width: i32 = 0,
    last_sent_height: i32 = 0,
    magnet: @import("magnetic.zig").State = .{},
    settling: bool = false,

    /// Whether a toplevel participates in this resize gesture.
    pub fn includes(self: *const ResizeSession, toplevel: *const Toplevel) bool {
        if (self.toplevel == toplevel) return true;
        const peer = self.peer orelse return false;
        return peer.toplevel == toplevel;
    }

    /// Native clients have independent configure/commit pacing. During a
    /// Classic paired drag their frame geometry instead follows one pointer.
    pub fn presentsPair(self: *const ResizeSession) bool {
        if (self.toplevel.server.world.workspaces.mode == .canvas) return false;
        const peer = self.peer orelse return false;
        return self.toplevel.backend == .xdg and peer.toplevel.backend == .xdg;
    }

    /// Whether either participant is still waiting for its client configure.
    pub fn hasOutstandingConfigure(self: *const ResizeSession) bool {
        if (self.outstanding_configure != .none) return true;
        const peer = self.peer orelse return false;
        return peer.outstanding_configure != .none;
    }
};
