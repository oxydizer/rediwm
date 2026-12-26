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
