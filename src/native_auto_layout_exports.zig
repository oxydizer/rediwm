// Link the layout C ABI only in full scene/protocol objects. Seat-only
// replays import the shared geometry helpers but keep their independent
// C dispatch records, just as before native Scrolling was introduced.
const layout = @import("native_auto_layout.zig");

comptime {
    @export(&layout.window_divider_begin, .{ .name = "window_divider_begin" });
    @export(&layout.window_divider_drag, .{ .name = "window_divider_drag" });
    @export(&layout.window_divider_end, .{ .name = "window_divider_end" });
    @export(&layout.desktop_layout_enabled, .{ .name = "desktop_layout_enabled" });
    @export(&layout.desktop_layout_set, .{ .name = "desktop_layout_set" });
    @export(&layout.desktop_layout_set_scrolling, .{ .name = "desktop_layout_set_scrolling" });
    @export(&layout.window_toggle_floating, .{ .name = "window_toggle_floating" });
    @export(&layout.desktop_layout_workspace_toggle, .{ .name = "desktop_layout_workspace_toggle" });
    @export(&layout.desktop_layout_workspace_set, .{ .name = "desktop_layout_workspace_set" });
    @export(&layout.window_layout_action, .{ .name = "window_layout_action" });
    @export(&layout.desktop_layout_sync, .{ .name = "desktop_layout_sync" });
}
