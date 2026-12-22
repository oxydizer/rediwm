comptime {
    _ = @import("volume_bus");
}
extern fn rediwm_test_volume_monitor() void;

extern fn rediwm_test_volume_operations() void;

pub fn main() void {
    rediwm_test_volume_monitor();
    rediwm_test_volume_operations();
}
