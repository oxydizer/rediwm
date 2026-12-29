//! Compatibility path for the earlier extraction; the stable-ID model owns all policy.
pub const Drill = @import("drill_model.zig").Drill;

test {
    _ = @import("drill_model.zig");
}
