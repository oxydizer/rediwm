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
pub const fixture_chrome = @import("ui/window_chrome.zig");

export fn bandClick(server: *@import("native_scene").struct_server, x: f64, y: f64, up_x: f64, click: bool) void {
    const band = @import("native_band.zig");
    const target = band.hit(server, x, y) orelse return;
    band.mark(target.surface, target.slot);
    band.release(target.surface, up_x, y, click);
}

pub var fixture_width: i32 = 4;
pub var fixture_fill: u32 = 0xff00ff00;
export fn fixtureStyle(width: i32, fill: u32) void {
    fixture_width = width;
    fixture_fill = fill;
}
