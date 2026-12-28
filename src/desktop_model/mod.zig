//! Backend-neutral desktop policy. This module intentionally has no imported
//! modules or C libraries. Backends convert their own ABI types at the edge.
pub const Floating = @import("floating.zig");
pub const geometry = @import("geometry.zig");
pub const auto_layout = @import("auto_layout.zig");
pub const paired_presentation = @import("paired_presentation.zig");

test {
    _ = Floating;
    _ = geometry;
    _ = auto_layout;
    _ = paired_presentation;
}
