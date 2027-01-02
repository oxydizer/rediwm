//! Standalone move replay. One instance per drag, no surface pointers.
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

test "native move perimeter follows actual translation and retires without corner trails" {
    const expect = std.testing.expect;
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
