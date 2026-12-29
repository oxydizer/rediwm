//! Compatibility import for the original Classic rim extraction.
const shared = @import("preview_band_shared.zig");
pub const Slot = shared.Slot;
pub const width = shared.width;
pub const slotAt = shared.slotAt;
pub const paint = shared.paintRect;

test {
    _ = shared;
}
