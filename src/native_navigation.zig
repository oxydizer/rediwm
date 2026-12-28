//! Real libinput swipe and pinch navigation. The starting output is leased by
//! connector identity and layout revision; no retained client pointers.
const std = @import("std");
const c = @import("native_scene");
const Server = c.struct_server;
const Seat = c.struct_seat;
const canvas = @import("native_canvas.zig");
const layout = @import("native_auto_layout.zig");
const workspace = @import("native_workspace.zig");

const Lease = struct {
    output: u32,
    revision: u64,
    workspace_id: u32,
    selection: u64,

    fn ready(seat: *Seat) bool {
        const server: *Server = seat.server;
        if (!seat.inside or seat.inhibited or server.capture_suspended or seat.protocols.active != null or c.touch_active(&seat.touch) or
            !@import("native_seat_windows.zig").ipcReady(seat)) return false;
        if (server.desktop_input) |host| if (host.*.menu_open) |open| if (open(host.*.context)) return false;
        return true;
    }

    fn begin(seat: *Seat) ?Lease {
        if (!ready(seat)) return null;
        const server: *Server = seat.server;
        const x = c.wl_fixed_to_double(seat.x);
        const y = c.wl_fixed_to_double(seat.y);
        const index = for (server.heads[0..server.head_count], 0..) |output, i| {
            if (c.rediwm_snap_contains(output.box, x, y)) break i;
        } else return null;
        return .{
            .output = server.heads[index].mode.identity,
            .revision = server.capture_layout_revision,
            .workspace_id = workspace.active(server),
            .selection = seat.selection_generation,
        };
    }

    fn head(self: Lease, seat: *Seat) ?usize {
        if (!ready(seat)) return null;
        const server: *Server = seat.server;
        if (self.revision != server.capture_layout_revision or self.workspace_id != workspace.active(server) or self.selection != seat.selection_generation) return null;
        for (server.heads[0..server.head_count], 0..) |output, i| if (self.output == output.mode.identity) return i;
        return null;
    }
};

pub const Swipe = struct {
    lease: Lease,
    speed: f64,
    start: union(enum) { strip: layout.ManualView, camera: canvas.Offset },

    pub fn begin(seat: *Seat) ?Swipe {
        const lease = Lease.begin(seat) orelse return null;
        const index = lease.head(seat) orelse return null;
        const server: *Server = seat.server;
        const is_canvas = canvas.desktop_layout_canvas(server);
        const speed = if (server.desktop_input) |host| if (host.*.gesture_speed) |read| read(host.*.context, is_canvas) else 2 else 2;
        if (!std.math.isFinite(speed) or speed <= 0) return null;
        return .{
            .lease = lease,
            .speed = speed,
            .start = if (is_canvas) .{ .camera = canvas.swipeOffset(server) orelse return null } else .{ .strip = layout.manualView(server, index) orelse return null },
        };
    }

    pub fn valid(self: Swipe, seat: *Seat) bool {
        const index = self.lease.head(seat) orelse return false;
        return switch (self.start) {
            .strip => |saved| (layout.manualView(seat.server, index) orelse return false).horizontal == saved.horizontal,
            .camera => |saved| (canvas.swipeOffset(seat.server) orelse return false).zoom == saved.zoom,
        };
    }

    pub fn update(self: Swipe, seat: *Seat, dx: f64, dy: f64) bool {
        if (!std.math.isFinite(dx) or !std.math.isFinite(dy)) return false;
        const index = self.lease.head(seat) orelse return false;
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
        const index = self.lease.head(seat) orelse return;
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

pub const Pinch = struct {
    lease: Lease,
    camera: canvas.Pinch,

    fn enabled(server: *Server) bool {
        const host = server.desktop_input orelse return false;
        const read = host.*.canvas_pinch_enabled orelse return false;
        return read(host.*.context);
    }

    pub fn begin(seat: *Seat) ?Pinch {
        const lease = Lease.begin(seat) orelse return null;
        const server: *Server = seat.server;
        if (!enabled(server) or !canvas.desktop_layout_canvas(server) or seat.panel_hover) return null;
        // Match Classic: do not take a pinch that began on a client. Native
        // client gesture protocol forwarding is a separate feature.
        var sx: c.wl_fixed_t = undefined;
        var sy: c.wl_fixed_t = undefined;
        if (c.surface_at(server, seat.x, seat.y, &sx, &sy) != null) return null;
        const anchor: @import("camera.zig").Vec = .{ .x = c.wl_fixed_to_double(seat.x), .y = c.wl_fixed_to_double(seat.y) };
        return .{ .lease = lease, .camera = canvas.Pinch.begin(server, anchor) orelse return null };
    }

    pub fn valid(self: Pinch, seat: *Seat) bool {
        return self.lease.head(seat) != null and enabled(seat.server) and self.camera.usable(seat.server);
    }

    pub fn update(self: *Pinch, seat: *Seat, scale: f64) bool {
        _ = self.lease.head(seat) orelse return false;
        if (!enabled(seat.server)) return false;
        return self.camera.update(seat.server, scale);
    }

    pub fn finish(self: Pinch, seat: *Seat, canceled: bool) void {
        if (self.lease.head(seat) != null and self.camera.finish(seat.server, canceled)) return;
        self.camera.abandon(seat.server, true);
    }

    pub fn retire(self: Pinch, seat: *Seat, redraw: bool) void {
        self.camera.abandon(seat.server, redraw);
    }
};
