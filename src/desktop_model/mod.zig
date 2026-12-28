//! Backend-neutral desktop policies and logical geometry. ABI conversions stay in hosts.
pub const auto_layout = @import("auto_layout.zig");
pub const floating = @import("floating.zig");
pub const focus_order = @import("focus_order.zig");
pub const frame_placement = @import("frame_placement.zig");
pub const geometry = @import("geometry.zig");
pub const initial_placement = @import("initial_placement.zig");
pub const layout_undo = @import("layout_undo.zig");
pub const media_keys = @import("media_keys.zig");
pub const paired_presentation = @import("paired_presentation.zig");
pub const resize = @import("resize.zig");
pub const saved_layout = @import("saved_layout.zig");
pub const stacking = @import("stacking.zig");
pub const strip_motion = @import("strip_motion.zig");
pub const switcher_keys = @import("switcher_keys.zig");
pub const tab_group = @import("tab_group.zig");
pub const tab_landing = @import("tab_landing.zig");
pub const tile_drag = @import("tile_drag.zig");
pub const workspace_cycle = @import("workspace_cycle.zig");
pub const workspace_selection = @import("workspace_selection.zig");
pub const workspace_transfer = @import("workspace_transfer.zig");
pub const workspace_visibility = @import("workspace_visibility.zig");
pub const zones = @import("zones.zig");

test {
    _ = auto_layout;
    _ = floating;
    _ = focus_order;
    _ = frame_placement;
    _ = geometry;
    _ = initial_placement;
    _ = layout_undo;
    _ = media_keys;
    _ = paired_presentation;
    _ = resize;
    _ = saved_layout;
    _ = stacking;
    _ = strip_motion;
    _ = switcher_keys;
    _ = tab_group;
    _ = tab_landing;
    _ = tile_drag;
    _ = workspace_cycle;
    _ = workspace_selection;
    _ = workspace_transfer;
    _ = workspace_visibility;
    _ = zones;
}
