// Common to the standalone servers, desktop and socket-free request tests.
comptime {
    _ = @import("native_color.zig");
    _ = @import("native_decoration.zig");
    _ = @import("native_system_bell.zig");
    _ = @import("native_dialog.zig");
    _ = @import("native_xdg_foreign.zig");
    _ = @import("native_lock.zig");
    _ = @import("native_window.zig");
    _ = @import("native_output_geometry.zig");
    _ = @import("native_output_membership.zig");
    _ = @import("native_output_layout.zig");
    _ = @import("native_popup.zig");
    _ = @import("native_layer.zig");
    _ = @import("native_security.zig");
    _ = @import("native_foreign.zig");
    _ = @import("native_foreign_manager.zig");
    _ = @import("native_workspace_manager.zig");
    _ = @import("native_scale.zig");
    _ = @import("native_feedback.zig");
    _ = @import("native_pacing.zig");
    _ = @import("native_frame.zig");
    _ = @import("native_pixels.zig");
    _ = @import("native_hints.zig");
    _ = @import("native_conversion.zig");
    _ = @import("native_viewport.zig");
    if (@hasDecl(@import("native_scene"), "REDIWM_NATIVE_GPU")) _ = @import("native_dmabuf.zig");
}
