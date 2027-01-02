//! One applied floating move per shell. No retained surface pointers.
const std = @import("std");
const c = @import("native_scene");
const effects = @import("config").effects;
const border = @import("effects/border.zig");
const ribbon = @import("effects/ribbon.zig");
const Box = c.struct_rediwm_snap;
const Move = @This();

map_id: u64,
painted: Box = .{},
previous: Box,
preset: ribbon.Preset,
last_ms: ?u64 = null,
released: bool = false,

// Translate the shared mesh explicitly; Zig does not permit bit-casting
// between these extern structs.
fn nativeMesh(mesh: ribbon.Mesh) c.struct_rediwm_ribbon {
    return .{
        .count = mesh.count,
        .vertices = mesh.vertices,
        .color = mesh.color,
        .core_color = mesh.core_color,
        .edge = mesh.edge,
        .fade = mesh.fade,
        .motion = mesh.motion,
        .collapse = mesh.collapse,
    };
}

fn begin(grab: *const c.struct_grab, cfg: effects.Config) ?Move {
    if (!grab.interactive or grab.edges != 0 or grab.peer != null or grab.divider or grab.paired or
        grab.arrange or grab.grid_id != 0 or grab.rim_button != 0 or grab.restore_mode or
        !cfg.window_move.enabled) return null;
    const target: *c.struct_surface = grab.target orelse return null;
    if (target.map_id == 0 or target.root != target or target.fullscreen or target.maximized or
        target.minimized or target.tab_hidden or target.tile != 0 or target.automatic_box.width != 0 or
        target.layer_role or target.popup.parent != null) return null;
    const preset = cfg.find(cfg.window_move.preset) orelse return null;
    if (preset.opacity <= 0 or preset.lifetime_ms == 0) return null;
    return .{ .map_id = target.map_id, .previous = grab.initial, .preset = preset };
}

// Sample applied integer frame coordinates, never pointer deltas. Only
// movement refreshes the fade. Placement is relative to the frame origin.
fn sample(self: *Move, frame: Box, radius: f32, scale: f32, now_ms: u64) ?ribbon.Geometry {
    if (frame.width <= 0 or frame.height <= 0 or !(scale > 0) or !std.math.isFinite(scale)) return null;
    if (!self.released and (frame.x != self.previous.x or frame.y != self.previous.y)) self.last_ms = now_ms;
    self.previous = frame;
    const last = self.last_ms orelse return null;
    const duration = @min(self.preset.lifetime_ms, ribbon.stop_fade_ms);
    if (now_ms < last or now_ms - last >= duration) return null;
    const remaining = 1 - @as(f32, @floatFromInt(now_ms - last)) / @as(f32, @floatFromInt(duration));
    return border.mesh(@floatFromInt(frame.width), @floatFromInt(frame.height), radius, null,
        border.glowReach(self.preset, scale), remaining * remaining, self.preset);
}

// Logical damage precedes output projection and backdrop expansion.
// Call with the applied outer frame, including decoration, or id zero
// to retire. Never keep a surface across samples.
fn stage(self: *Move, id: u64, frame: Box, radius: f32, scale: f32, now_ms: u64, damage: *Box) ?ribbon.Geometry {
    const rect = @import("native_damage_rect.zig");
    if (self.painted.width > 0) rect.include(damage, self.painted);
    self.painted = .{};
    if (id == 0 or self.map_id != id) {
        self.map_id = 0;
        return null;
    }
    var glow = self.sample(frame, radius, scale, now_ms) orelse return null;
    glow.x +|= frame.x;
    glow.y +|= frame.y;
    self.painted = .{ .x = glow.x, .y = glow.y, .width = glow.width, .height = glow.height };
    rect.include(damage, self.painted);
    return glow;
}

const Server = c.struct_server;
const band = @import("native_band.zig");
const rects = @import("native_damage_rect.zig");

fn outer(initial: Box, applied: band.AppliedFrame) Box {
    const d = applied.depth;
    return .{
        .x = initial.x -| d, .y = initial.y -| d -| applied.header,
        .width = initial.width + 2 * d, .height = initial.height + 2 * d + applied.header,
    };
}

pub const Live = struct {
    drag: ?Move = null,
    layer: c.struct_move_perimeter = .{},
    layout: u64 = 0,

    // Retire the last projected pixels even when the owner is gone.
    // Keep the unclipped destination for Vulkan interpolation.
    pub fn update(self: *Live, server: *Server, damage: *Box, picker: bool) void {
        const was_visible = server.move_perimeter != null;
        server.move_perimeter = null;
        const screen = c.full_frame(server);
        if (was_visible) {
            const old = rects.local(screen, self.layer.box);
            if (old.width > 0) rects.include(damage, old);
        }
        if (!self.advance(server, picker)) {
            self.drag = null;
            return;
        }
        if (server.move_perimeter != null) {
            const current = rects.local(screen, self.layer.box);
            if (current.width > 0) rects.include(damage, current);
            if (!was_visible) c.desktop_changed(server);
        }
    }

    fn advance(self: *Live, server: *Server, picker: bool) bool {
        const seat: *c.struct_seat = server.seat orelse return false;
        const held = seat.grab.target != null;
        if (!held and self.drag == null) return false;
        const ready = server.move_ready orelse return false;
        const anim = @import("ui").anim;
        if (!seat.active or server.head_count != 1 or server.heads[0].hdr_white != 0 or
            server.locker != null or server.guard_view != null or server.workspace_smoke != null or
            server.capture_suspended or server.desktop_capture_pending != null or picker or
            server.captures.next != &server.captures or server.desktop_gone != 0 or server.joining_window != 0 or
            !anim.enabled() or anim.reducedMotion()) return false;
        const input = server.desktop_input orelse return false;
        const host = @import("root").Host.from(input.*.context orelse return false);
        const prefs = if (host.preferences) |*p| p else return false;
        const cfg = prefs.effects;
        if (!cfg.window_move.enabled or !ready(server) or
            !@import("native_backdrop.zig").backdrop_supported(server)) return false;
        // Resolve the live registration before dereferencing a grab.
        // Once released only the map ID survives.
        var it = @import("native_resource.zig").Surfaces.init(&server.surfaces);
        const s = while (it.next()) |surface| {
            if (if (held) seat.grab.target == surface else surface.map_id == self.drag.?.map_id) break surface;
        } else return false;
        const candidate: ?Move = if (held) (begin(&seat.grab, cfg) orelse return false) else null;
        const id = s.map_id;
        if (s.root != s or s.tab_hidden or s.desktop_hidden or s.minimized or s.visual.visible_outputs != 1 or
            !@import("native_surface_role.zig").presentAny(s) or !@import("native_workspace.zig").visible(s) or
            s.strip_output != 0 or s.owner != null or s.modal or s.x_unmanaged or
            (held and !seat.grab.moved)) return false;
        const applied = band.moveFrame(s) orelse return false;
        const head = &server.heads[0];
        if (head.mode.scale == 0 or head.box.width <= 0 or head.box.height <= 0) return false;
        if (self.drag == null or self.drag.?.map_id != id or (held and self.drag.?.released)) {
            self.drag = candidate orelse return false;
            self.drag.?.previous = outer(seat.grab.initial, applied);
            self.layout = server.capture_layout_revision;
        }
        const drag = &self.drag.?;
        if (self.layout != server.capture_layout_revision or
            !std.meta.eql(drag.preset, cfg.find(cfg.window_move.preset) orelse return false) or
            drag.previous.width != applied.box.width or drag.previous.height != applied.box.height or
            (!held and !std.meta.eql(drag.previous, applied.box))) return false;
        drag.released = !held;
        const scale = @as(f32, @floatFromInt(head.mode.scale)) / c.SCALE_UNIT;
        const now: u64 = @intCast(@max(0, anim.nowMs()));
        var logical: Box = .{};
        const geo = drag.stage(id, applied.box, applied.radius, scale, now, &logical) orelse return held;
        const pixels = c.output_pixels(head, drag.painted);
        if (rects.local(head.pixels, pixels).width == 0) return false;
        self.layer = .{
            .map_id = id, .layout = self.layout,
            .tree_x = s.tree.*.node.x, .tree_y = s.tree.*.node.y,
            .box = pixels, .mesh = nativeMesh(geo.mesh),
        };
        server.move_perimeter = &self.layer;
        return true;
    }
};

test "native move perimeter follows actual translation and retires without corner trails" {
    const expect = std.testing.expect;
    const decorated = outer(.{ .x = 10, .y = 40, .width = 100, .height = 60 },
        .{ .box = .{}, .depth = 2, .header = 14, .radius = 8 });
    try std.testing.expectEqualDeep(Box{ .x = 8, .y = 24, .width = 104, .height = 78 }, decorated);
    const head: c.struct_output_head = .{
        .box = .{ .width = 320, .height = 200 },
        .pixels = .{ .width = 400, .height = 250 },
    };
    const projected = c.output_pixels(&head, decorated);
    try expect(projected.x == 10 and projected.y == 30 and projected.width == 130);
    var grab: c.struct_grab = .{};
    var target: c.struct_surface = .{ .map_id = 7 };
    target.root = &target;
    grab.target = &target;
    grab.interactive = true;
    grab.initial = .{ .x = -30, .width = 320, .height = 200 };
    var cfg: effects.Config = .{};
    try expect(begin(&grab, cfg) == null);
    cfg.window_move.enabled = true;
    grab.edges = 1;
    try expect(begin(&grab, cfg) == null);
    grab.edges = 0;
    grab.grid_id = 1;
    try expect(begin(&grab, cfg) == null);
    grab.grid_id = 0;
    target.tile = 1;
    try expect(begin(&grab, cfg) == null);
    target.tile = 0;
    var move = begin(&grab, cfg).?;
    move.preset.color = .{ 1, 0, 0, 1 };
    var frame = grab.initial;
    try expect(move.sample(frame, 12, 1.25, 10) == null);
    frame.x += 1;
    const first = move.sample(frame, 12, 1.25, 20).?;
    try expect(first.x < 0 and first.y < 0 and first.width > frame.width and first.height > frame.height);
    try expect(first.mesh.count == 74 and @import("native_perimeter.zig").valid(&first.mesh));
    try expect(first.mesh.color[3] == move.preset.opacity);
    const native = nativeMesh(first.mesh);
    try expect(@import("native_perimeter.zig").valid(&native));
    try std.testing.expectEqualDeep(first.mesh.vertices, native.vertices);
    try std.testing.expectEqualDeep(first.mesh.color, native.color);
    try std.testing.expectEqualDeep(first.mesh.core_color, native.core_color);
    try std.testing.expectEqualDeep(first.mesh.fade, native.fade);
    try std.testing.expectEqualDeep(first.mesh.motion, native.motion);
    try std.testing.expectEqual(first.mesh.collapse, native.collapse);
    try std.testing.expectEqual(first.mesh.count, native.count);

    move.released = true;
    frame.y += 5;
    const half = move.sample(frame, 12, 1.25, 245).?;
    try expect(half.mesh.vertices[0][3] == 0.25);
    try expect(move.sample(frame, 12, 1.25, 470) == null);

    var drag = begin(&grab, cfg).?;
    drag.preset.color = move.preset.color;
    var damage: Box = .{};
    const a = drag.stage(7, frame, 12, 1.25, 500, &damage).?;
    damage = .{};
    frame.x += 40;
    const b = drag.stage(7, frame, 12, 1.25, 516, &damage).?;
    try expect(damage.x == a.x and damage.width == b.width + 40);
    damage = .{};
    target.map_id = 8;
    try expect(drag.stage(target.map_id, frame, 12, 1.25, 532, &damage) == null);
    try expect(damage.x == b.x and damage.width == b.width);
    damage = .{};
    try expect(drag.stage(7, frame, 12, 1.25, 548, &damage) == null and damage.width == 0);
}
