//! Focused standalone tests, no Settings nor compositor link required.
test {
    _ = @import("app_kit/touchpad_momentum.zig");
    _ = @import("native_touchpad_physics.zig");
}
