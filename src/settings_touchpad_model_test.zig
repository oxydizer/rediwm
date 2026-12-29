//! Focused standalone tests, no Settings nor compositor link required.
test {
    _ = @import("control_center/touchpad_gesture.zig");
    _ = @import("native_touchpad_physics.zig");
}
