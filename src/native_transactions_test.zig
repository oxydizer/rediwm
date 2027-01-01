// Object root for the transaction fixtures.
comptime {
    _ = @import("native_core.zig");
    _ = @import("native_snap_preview.zig");
    _ = @import("native_render_views.zig");
    _ = @import("native_protocols.zig");
}

pub var fixture_accent: ?[4]f32 = null;
export fn fixtureAccent(enabled: bool) void {
    fixture_accent = if (enabled) .{ 1, 0, 0, 1 } else null;
}
pub var fixture_band = false;
export fn fixtureBand(enabled: bool) void {
    fixture_band = enabled;
}
export fn bandHit(server: *@import("native_scene").struct_server, x: f64, y: f64) i32 {
    const target = @import("native_band.zig").hit(server, x, y) orelse return -1;
    return @backingInt(target.slot);
}

export fn bandClick(server: *@import("native_scene").struct_server, x: f64, y: f64, up_x: f64, click: bool) void {
    const band = @import("native_band.zig");
    const target = band.hit(server, x, y) orelse return;
    band.mark(target.surface, target.slot);
    band.release(target.surface, up_x, y, click);
}

pub var fixture_radius: f32 = 0;
export fn fixtureRadius(value: f32) void {
    fixture_radius = value;
}
pub var fixture_shape: []const u8 = "";
/// An outline with a notch 40 deep in its right side, or none.
export fn fixtureShape(enabled: bool) void {
    fixture_shape = if (enabled) "0 0, -0 0, -0 200, -40 200, -40 260, -0 260, -0 -0, 0 -0" else "";
}
pub var fixture_width: i32 = 4;
var fixture_narrow: ?*@import("native_scene").struct_surface = null;
pub fn fixtureWidth(s: *@import("native_scene").struct_surface) i32 {
    return if (fixture_narrow == s) 0 else fixture_width;
}
export fn fixtureButtonsSurface(s: ?*@import("native_scene").struct_surface) void {
    fixture_narrow = s;
}
export fn fixtureResizeEdges(server: *@import("native_scene").struct_server, x: f64, y: f64) u32 {
    const target = @import("native_band.zig").hit(server, x, y) orelse return 0;
    return target.resize_edges;
}
pub var fixture_fill: u32 = 0xff00ff00;
export fn fixtureStyle(width: i32, fill: u32) void {
    fixture_width = width;
    fixture_fill = fill;
}

pub var fixture_backing: u32 = 0;
pub var fixture_ink: [3]u32 = .{ 0xffff0000, 0xff00ff00, 0xff0000ff };
pub var fixture_hover: ?[2]f64 = null;
pub var fixture_hover_tint: u32 = 0;
pub var fixture_active_tint: u32 = 0;
export fn fixtureChrome(backing: u32, outer: u32, inner: u32, tint: u32, active: u32) void {
    fixture_backing = backing;
    fixture_ink = .{ outer, fixture_fill, inner };
    fixture_hover_tint = tint;
    fixture_active_tint = active;
}
export fn fixtureHover(x: f64, y: f64, inside: bool) void {
    fixture_hover = if (inside) .{ x, y } else null;
}

export fn fixturePressed(server: *@import("native_scene").struct_server, x: f64, y: f64, pressed: bool) void {
    const band = @import("native_band.zig");
    const target = band.hit(server, x, y) orelse return;
    band.mark(target.surface, if (pressed) target.slot else null);
}

export fn fixtureHoverNeedsFrame(server: *@import("native_scene").struct_server) bool {
    return @import("native_band.zig").hoverNeedsFrame(server);
}

pub var fixture_lighting: @import("ui").control_band_ink.Lighting = .{};
pub var fixture_glow: @import("ui").border_glow.Light = .{};
export fn fixtureSculpt(enabled: bool) void {
    fixture_lighting = if (enabled) .{ .rest = .raised, .hover = .inset, .depth = 1, .angle = 0, .dark = .{ 0, 0, 0, 0.6 }, .light = .{ 1, 1, 1, 0.15 } } else .{};
    fixture_glow = if (enabled) .{ .reach = 20, .radius = 10, .depth = 3, .color = .{ 1, 0, 0, 0.75 } } else .{};
}

export fn fixturePairPublish(server: *@import("native_scene").struct_server, a: *@import("native_scene").struct_surface, first: *const @import("native_scene").struct_half_placement, b: *@import("native_scene").struct_surface, second: *const @import("native_scene").struct_half_placement) bool {
    return @import("native_pair_presentation.zig").publish(server, a, first.*, b, second.*);
}
export fn fixturePairSettle(server: *@import("native_scene").struct_server) void {
    @import("native_pair_presentation.zig").settle(server);
}
export fn fixturePairActive(server: *@import("native_scene").struct_server) bool {
    return @import("native_pair_presentation.zig").active(server);
}
export fn fixturePairFrame(s: *@import("native_scene").struct_surface, out: *@import("native_scene").struct_rediwm_snap, acquired: bool) bool {
    const band = @import("native_band.zig");
    const frame = (if (acquired) band.appliedFrame(s) else band.displayedFrame(s)) orelse return false;
    out.* = frame.box;
    return true;
}

// The first commit of a toplevel, up to its first configure.
export fn test_window_open(surface: *@import("native_scene").struct_surface) void {
    @import("native_placement.zig").open(surface);
    @import("native_scene").window_configure(surface);
}
