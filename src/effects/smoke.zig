//! Shared snapshot and fragment uniforms for smoke transitions.
const std = @import("std");
const ui = @import("ui");
const sn = @import("../node.zig");
const Top = @import("../Toplevel.zig");
const SmokeColor = @import("config").loader.SmokeColor;

pub const Vec = @Vector(2, f32);
pub fn pair(x: f32, y: f32) Vec {
    return .{ x, y };
}
pub fn both(value: f32) Vec {
    return @splat(value);
}

pub const Frame = struct {
    origin: Vec,
    size: Vec,
    zoom: f32,
    x: i32,
    y: i32,

    pub fn of(top: *Top, now: i64) Frame {
        const zone = @import("../hybrid_zones.zig").forWindow(top);
        const world = &top.server.world;
        const lift = top.dragLiftOffset();
        const x = top.visualX(now) + top.rail.dx - lift.x;
        const y = top.visualY(now) + top.rail.dy - lift.y;
        const dx: f64 = @floatFromInt(x);
        const dy: f64 = @floatFromInt(y);
        const at = if (zone) |view| view.display(dx, dy) else world.toLayout(dx, dy);
        const zoom = if (zone) |view| view.scale else world.camera.zoom();
        const scale: f32 = @floatCast(zoom * top.worldScale() * top.drag_lift_value);
        return .{ .origin = pair(@floatCast(at.x), @floatCast(at.y)), .zoom = @floatCast(zoom), .x = x, .y = y, .size = pair(@floatFromInt(top.chrome_width), @floatFromInt(top.chrome_height)) * both(scale) };
    }

    pub fn center(self: Frame) Vec {
        return self.origin + self.size * both(0.5);
    }
};

pub fn allowed(top: *Top) bool {
    const server = top.server;
    return server.locker == null and !server.greeter_mode and !server.shutting_down and
        ui.anim.enabled() and !ui.anim.reducedMotion() and ui.anim.speed() > 0 and
        top.frame_tree.node.enabled and top.backend != .placeholder and !top.minimized and
        top.chrome_width > 0 and top.chrome_height > 0 and !top.isFullscreen() and
        @import("../workspaces.zig").visible(top);
}

pub fn bottom(top: *Top, frame: Frame) Vec {
    const output = top.currentOutput() orelse return frame.center() + frame.size;
    const box = output.cached_box;
    return pair(@floatFromInt(box.x + @divTrunc(box.width, 2)), @floatFromInt(box.y + box.height));
}

pub fn smooth(value: f32) f32 {
    const t = std.math.clamp(value, 0, 1);
    return t * t * (3 - 2 * t);
}

pub const trail_count = 16;
const Packet = [4]f32;
fn pack(point: Vec, size: Vec) Packet {
    return .{ point[0], point[1], size[0], size[1] };
}

pub const Cloud = struct {
    tree: *sn.Tree,
    picture: *sn.Buffer,
    // Canvas, window, body, timing, tint and the deposited path. Only attach
    // this pointer after moving the Cloud into its final stable host.
    data: [5 + trail_count]Packet = @splat(@splat(0)),

    pub fn create(top: *Top) !Cloud {
        const projection = @import("../projection.zig");
        const tree = try top.server.world.tree.createSceneTree();
        errdefer tree.node.destroy();
        if (!projection.setTreeInert(&tree.node, true) or !projection.setTreeUnclipped(&tree.node, true) or
            !projection.setTreeOutput(&tree.node, @import("../workspaces.zig").outputFor(top)) or
            !projection.setTreeViewport(&tree.node, @import("../hybrid_zones.zig").forWindow(top))) return error.OutOfMemory;
        tree.node.placeAbove(&top.frame_tree.node);
        const picture = try @import("window_minimize.zig").captureClosingFrame(top, tree);
        return .{ .tree = tree, .picture = picture };
    }

    pub fn render(self: *Cloud, frame: Frame, body: Vec, size: Vec, timing: Packet, choice: SmokeColor) void {
        const palette = ui.theme.shellPalette();
        self.data[4] = switch (choice) {
            .foreground => palette.window_fg,
            .background => palette.window_bg,
            .accent => palette.accent,
            .danger => palette.danger,
            .black => palette.smoke_black,
        };
        self.data[1] = pack(frame.center(), frame.size);
        self.data[2] = pack(body, size);
        self.data[3] = timing;
        const margin = both(@reduce(.Min, frame.size) * 0.24);
        var low = @min(frame.origin, body - size * both(0.78));
        var high = @max(frame.origin + frame.size, body + size * both(0.78));
        for (self.data[5..]) |knot| {
            if (knot[3] <= 0) continue;
            const point = pair(knot[0], knot[1]);
            low = @min(low, point - both(knot[2] * 1.6));
            high = @max(high, point + both(knot[2] * 1.6));
        }
        // The quad follows the union, including freely drifting old curls.
        // Changing its revision damages both the old and new projected boxes.
        const zoom = both(frame.zoom);
        const start = @floor((low - margin - frame.origin) / zoom);
        const extent = @ceil((high + margin - frame.origin) / zoom) - start;
        self.data[0] = pack(frame.origin + start * zoom, extent * zoom);
        self.tree.node.setPosition(frame.x, frame.y);
        self.picture.node.setPosition(@intFromFloat(start[0]), @intFromFloat(start[1]));
        self.picture.setDestSize(@intFromFloat(extent[0]), @intFromFloat(extent[1]));
        self.picture.smoke = &self.data;
        self.picture.smoke_revision = @max(1, self.picture.smoke_revision +% 1);
        self.picture.node.touch();
    }
};
