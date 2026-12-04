//! Pin a touchpad gesture to the Canvas zone it started in.
const std = @import("std");
const Input = @import("Input.zig");
const zones = @import("hybrid_zones.zig");
const Zone = @import("config").workspace_layout.Zone;
const Self = @This();
slot: u8,
start: Zone,
x: f64,
y: f64,
dx: f64 = 0,
dy: f64 = 0,

pub fn canvasAt(input: *Input) u8 {
    if (!input.server.world.workspaces.active) return 0;
    const out = @import("Output.zig").atLayout(input.server, input.cursor.x, input.cursor.y) orelse return 0;
    const id = zones.at(out, input.cursor.x, input.cursor.y) orelse return 0;
    const z = zones.settings(&input.server.world.workspaces, id) orelse return 0;
    return if (z.mode == .canvas) id else 0;
}

pub fn begin(input: *Input, is_pinch: bool) bool {
    const slot = canvasAt(input);
    if (slot == 0 or input.server.locker != null or input.active_buttons != 0 or input.cursor_mode != .passthrough or input.seat.pointerHasGrab() or input.server.switcher.active()) return false;
    const hit = @import("scene_data.zig").hitTest(input.server, input.cursor.x, input.cursor.y);
    if (hit != .none and hit != .desktop and hit != .chrome) return false;
    const ws = &input.server.world.workspaces;
    const v = zones.view(ws.slots[slot - 1].output orelse return false, slot) orelse return false;
    const p = v.source(input.cursor.x, input.cursor.y);
    input.zone_gesture = .{ .slot = slot, .start = zones.settings(ws, slot).?, .x = p.x, .y = p.y };
    input.gesture = if (is_pinch) .compositor_pinch else .compositor_swipe;
    return true;
}

/// Libinput reports ordinary two-finger movement as scroll axes. Keep that
/// sequence on the starting Canvas just like a compositor swipe.
pub fn fingerAxis(input: *Input, hit: @import("scene_data.zig").Hit, dx: f64, dy: f64) bool {
    if (!input.finger_pan or input.zone_gesture == null) {
        if ((dx == 0 and dy == 0) or (hit != .none and hit != .desktop) or input.gesture != .none or !begin(input, false)) return false;
        input.finger_pan = true;
    }
    if (dx == 0 and dy == 0) {
        end(input, false);
        input.finger_pan = false;
        input.gesture = .none;
    } else if (input.zone_gesture) |*g| g.swipe(input, dx, dy);
    return true;
}

fn limit(n: f64) i32 {
    return zones.round(std.math.clamp(n, -(1 << 20), 1 << 20));
}

pub fn pinch(self: *Self, input: *Input, ratio: f64) void {
    if (!std.math.isFinite(ratio) or ratio <= 0) return;
    const ws = &input.server.world.workspaces;
    const z = zones.edit(ws, self.slot) orelse return;
    const out = ws.slots[self.slot - 1].output orelse return;
    const percent: u8 = @intFromFloat(@round(std.math.clamp(zones.f(self.start.zoom) * ratio, 50, 150)));
    if (z.zoom == percent) return;
    z.zoom = percent;
    const v = zones.view(out, self.slot) orelse return;
    const p = v.source(input.cursor.x, input.cursor.y);
    z.pan_x = limit(zones.f(z.pan_x) + self.x - p.x);
    z.pan_y = limit(zones.f(z.pan_y) + self.y - p.y);
    zones.changed(input.server, self.slot);
}
pub fn swipe(self: *Self, input: *Input, dx: f64, dy: f64) void {
    const z = zones.edit(&input.server.world.workspaces, self.slot) orelse return;
    const speed = input.server.config.input.pan_speed * 100 / zones.f(z.zoom);
    self.dx -= dx * speed;
    self.dy -= dy * speed;
    z.pan_x = limit(zones.f(self.start.pan_x) + self.dx);
    z.pan_y = limit(zones.f(self.start.pan_y) + self.dy);
    zones.panChanged(input.server, self.slot);
}
pub fn end(input: *Input, cancelled: bool) void {
    const g = input.zone_gesture orelse return;
    input.zone_gesture = null;
    if (cancelled) if (zones.edit(&input.server.world.workspaces, g.slot)) |z| {
        z.* = g.start;
        zones.changed(input.server, g.slot);
    };
}
