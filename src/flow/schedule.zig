//! Resolve the next real wall-clock deadline once. Reuse Clock's local
//! calendar handling and Night Light's solar calculations.
const std = @import("std");
const clock = @import("../clock/alert_model.zig");
const solar = @import("../night_light/solar.zig");
const rules = @import("rules.zig");

pub const Deadline = struct { epoch: i64, trigger: bool = true };

pub fn next(rule: rules.Rule, now: i64) !Deadline {
    if (rule.trigger == .daily) {
        const minutes = try rules.timeOfDay(rule.match);
        return .{ .epoch = clock.nextAlarm(.{ .hour = @intCast(minutes / 60), .minute = @intCast(minutes % 60) }, now) };
    }
    const location = try rules.coordinates(rule.match);
    const day = std.time.s_per_day;
    const step = 5 * std.time.s_per_min;
    // Standard apparent sunset (solar center 0.833 degrees below horizon).
    const horizon = -0.833;
    var above = solar.elevation(now, location.lat, location.lon) > horizon;
    var t = now + step;
    while (t <= now + 2 * day) : (t += step) {
        const current = solar.elevation(t, location.lat, location.lon) > horizon;
        if (above and !current) {
            var lo = t - step;
            var hi = t;
            while (hi - lo > 1) {
                const mid = lo + @divFloor(hi - lo, 2);
                if (solar.elevation(mid, location.lat, location.lon) > horizon) lo = mid else hi = mid;
            }
            return .{ .epoch = hi };
        }
        above = current;
    }
    // No sunset near a pole today. Recalculate tomorrow without firing.
    return .{ .epoch = now + day, .trigger = false };
}
