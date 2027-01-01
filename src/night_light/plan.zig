//! What Night Light shows now, and when to look again. Shared by both backends;
//! no clock and no display in here.
const std = @import("std");
const schedule = @import("config").schedule;
const solar = @import("solar.zig");
const Config = schedule.NightLightConfig;

pub const neutral: u16 = 6500;

pub const Plan = struct {
    temperature: u16 = neutral,
    phase: schedule.Phase = .off,
    next_change_unix: ?i64 = null,
    /// Null: nothing changes by itself, so no timer.
    wait_ms: ?u32 = null,
};

pub fn at(config: Config, now_unix: i64, utc_offset_s: i32) Plan {
    if (!config.enabled) return .{};
    switch (config.schedule) {
        .always => return .{ .temperature = config.temperature, .phase = .night },
        .fixed => {
            const eval = schedule.evaluate(config, now_unix, utc_offset_s);
            return .{
                .temperature = eval.temperature,
                .phase = eval.phase,
                .next_change_unix = eval.next_change_unix,
                // 10 s during a ramp, else the next change. A minute at most:
                // the clock can be set, and stops during suspend.
                .wait_ms = if (eval.phase == .to_night or eval.phase == .to_day)
                    10_000
                else
                    @intCast(@max(1, @min(if (eval.next_change_unix) |next| next - now_unix else 60, 60)) * 1000),
            };
        },
        .sun => {
            const lat = config.latitude orelse 0.0;
            const lon = config.longitude orelse 0.0;
            const elevation = solar.elevation(now_unix, lat, lon);
            const rising = solar.elevation(now_unix + 60, lat, lon) > elevation;
            var plan: Plan = .{ .wait_ms = 60_000 };
            if (elevation >= 0.0) {
                plan.phase = .day;
                plan.temperature = config.day_temperature;
            } else if (elevation <= -6.0) {
                plan.phase = .night;
                plan.temperature = config.temperature;
            } else {
                plan.phase = if (rising) .to_day else .to_night;
                const progress = -elevation / 6.0; // 0.0 at day (0°), 1.0 at night (-6°)
                // Interpolate in mireds:
                const mired_day = 1_000_000.0 / @as(f64, @floatFromInt(config.day_temperature));
                const mired_night = 1_000_000.0 / @as(f64, @floatFromInt(config.temperature));
                plan.temperature = @intFromFloat(@round(1_000_000.0 / (mired_day + progress * (mired_night - mired_day))));
            }
            return plan;
        },
    }
}

test "night light plan needs a timer only when something changes by itself" {
    const t = std.testing;
    var config: Config = .{ .temperature = 3400, .start = 21 * 60, .end = 7 * 60, .transition_minutes = 30 };
    config.enabled = false;
    try t.expectEqual(Plan{}, at(config, 0, 0));
    config.enabled = true;
    config.schedule = .always;
    try t.expectEqual(Plan{ .temperature = 3400, .phase = .night }, at(config, 0, 0));
    config.schedule = .fixed;
    const noon = 12 * 3600;
    const day = at(config, noon, 0);
    try t.expect(day.phase == .day and day.wait_ms.? == 60_000);
    // Never past the change itself.
    try t.expectEqual(@as(?u32, 20_000), at(config, 21 * 3600 - 20, 0).wait_ms);
    const ramp = at(config, 21 * 3600 + 900, 0);
    try t.expect(ramp.phase == .to_night and ramp.wait_ms.? == 10_000 and ramp.temperature > 3400 and ramp.temperature < day.temperature);
    // The offset is part of the local time.
    try t.expect(at(config, noon, 11 * 3600).phase == .night);
    config.schedule = .sun;
    config.latitude = 0;
    config.longitude = 0;
    try t.expect(at(config, noon, 0).phase == .day and at(config, 0, 0).phase == .night);
    try t.expectEqual(@as(?u32, 60_000), at(config, 0, 0).wait_ms);
}
