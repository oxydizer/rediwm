//! Real libinput three-finger navigation. The starting output is leased by
//! connector identity and layout revision; no retained client pointers.
const std = @import("std");
const c = @import("native_scene");
const Server = c.struct_server;
const Seat = c.struct_seat;
const canvas = @import("native_canvas.zig");
const layout = @import("native_auto_layout.zig");
const workspace = @import("native_workspace.zig");

pub const Swipe = struct {
    output: u32,
    revision: u64,
    workspace_id: u32,
    selection: u64,
    speed: f64,
    start: union(enum) { strip: layout.ManualView, camera: canvas.Offset },

    fn ready(seat: *Seat) bool {
        const server: *Server = seat.server;
        if (!seat.inside or seat.inhibited or server.capture_suspended or seat.protocols.active != null or c.touch_active(&seat.touch) or
            !@import("native_seat_windows.zig").ipcReady(seat)) return false;
        if (server.desktop_input) |host| if (host.*.menu_open) |open| if (open(host.*.context)) return false;
        return true;
    }

    pub fn begin(seat: *Seat) ?Swipe {
        if (!ready(seat)) return null;
        const server: *Server = seat.server;
        const x = c.wl_fixed_to_double(seat.x);
        const y = c.wl_fixed_to_double(seat.y);
        const index = for (server.heads[0..server.head_count], 0..) |output, i| {
            if (c.rediwm_snap_contains(output.box, x, y)) break i;
        } else return null;
        const is_canvas = canvas.desktop_layout_canvas(server);
        const speed = if (server.desktop_input) |host| if (host.*.gesture_speed) |read| read(host.*.context, is_canvas) else 2 else 2;
        if (!std.math.isFinite(speed) or speed <= 0) return null;
        return .{
            .output = server.heads[index].mode.identity,
            .revision = server.capture_layout_revision,
            .workspace_id = workspace.active(server),
            .selection = seat.selection_generation,
            .speed = speed,
            .start = if (is_canvas) .{ .camera = canvas.swipeOffset(server) orelse return null } else .{ .strip = layout.manualView(server, index) orelse return null },
        };
    }

    fn head(self: Swipe, seat: *Seat) ?usize {
        if (!ready(seat)) return null;
        const server: *Server = seat.server;
        if (self.revision != server.capture_layout_revision or self.workspace_id != workspace.active(server) or self.selection != seat.selection_generation) return null;
        for (server.heads[0..server.head_count], 0..) |output, i| if (self.output == output.mode.identity) return i;
        return null;
    }

    pub fn update(self: Swipe, seat: *Seat, dx: f64, dy: f64) bool {
        if (!std.math.isFinite(dx) or !std.math.isFinite(dy)) return false;
        const index = self.head(seat) orelse return false;
        const server: *Server = seat.server;
        switch (self.start) {
            .strip => |saved| {
                const now = layout.manualView(server, index) orelse return false;
                if (now.horizontal != saved.horizontal) return false;
                return layout.setManualView(server, index, now.value - self.speed * (if (now.horizontal) dx else dy), true);
            },
            .camera => |saved| {
                const now = canvas.swipeOffset(server) orelse return false;
                if (now.zoom != saved.zoom) return false;
                canvas.pan(server, now.x - dx * self.speed / now.zoom, now.y - dy * self.speed / now.zoom) catch return false;
                return true;
            },
        }
    }

    pub fn cancel(self: Swipe, seat: *Seat) void {
        const index = self.head(seat) orelse return;
        const server: *Server = seat.server;
        switch (self.start) {
            .strip => |saved| {
                const now = layout.manualView(server, index) orelse return;
                if (now.horizontal != saved.horizontal) return;
                _ = layout.setManualView(server, index, saved.value, saved.manual);
            },
            .camera => |saved| {
                const now = canvas.swipeOffset(server) orelse return;
                if (now.zoom != saved.zoom) return;
                canvas.pan(server, saved.x, saved.y) catch {};
            },
        }
    }
};
