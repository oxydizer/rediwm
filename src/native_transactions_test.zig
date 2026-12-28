// Object root for the transaction fixtures.
comptime {
    _ = @import("native_core.zig");
    _ = @import("native_snap_preview.zig");
    _ = @import("native_render_views.zig");
    _ = @import("native_protocols.zig");
}

// The first commit of a toplevel, up to its first configure.
export fn test_window_open(surface: *@import("native_scene").struct_surface) void {
    @import("native_placement.zig").open(surface);
    @import("native_scene").window_configure(surface);
}
