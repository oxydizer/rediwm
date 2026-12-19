//! Noninstalled entry point. The test runner supplies the PAM outcome.
//! The compositor and its real worker are the same modules as in the build.
const std = @import("std");

extern fn rediwm_test_auth_scenario(value: c_int) void;

pub fn main(init: std.process.Init) u8 {
    const value = init.minimal.environ.getPosix("REDIWM_TEST_AUTH_SCENARIO") orelse return 2;
    const scenario = std.fmt.parseInt(u8, value, 10) catch return 2;
    if (scenario > 4) return 2;
    rediwm_test_auth_scenario(scenario);
    return @import("desktop").main(init);
}
