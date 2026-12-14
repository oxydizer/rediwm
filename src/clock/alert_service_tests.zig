const std = @import("std");
const model = @import("alert_model.zig");
const Zone = @import("timezone.zig").Zone;
const timerEvent = @import("alert_service.zig").timerEvent;

test "manual or automatic forward step skips a crossed alarm but delivers an elapsed countdown" {
    var zone = Zone.init("UTC").?;
    defer zone.deinit();
    var state: model.State = .{};
    const before: model.Moment = .{ .unix_s = 50, .boot_ms = 0 };
    try state.apply(.{ .save = .{ .minute = 1 } }, before, &zone);
    try state.apply(.{ .start = 1 }, before, &zone);
    const after: model.Moment = .{ .unix_s = 70, .boot_ms = 1000 };
    const event = try timerEvent(&state, &zone, after, .CANCELED);
    try std.testing.expect(event.rescheduled and event.due.timer and event.due.alarms.count() == 0);
    const alarm = &state.alarms[0];
    try std.testing.expect(alarm.enabled and !alarm.ringing);
    try std.testing.expectEqual(-1, alarm.last_day);
    try std.testing.expectEqual(std.time.s_per_day + 60, alarm.next_s);
    const late: model.Moment = .{ .unix_s = alarm.next_s + 10, .boot_ms = 2000 };
    try std.testing.expect((try timerEvent(&state, &zone, late, .SUCCESS)).due.alarms.isSet(0));
}

test "timer cancellation across DST rollback restores only an unfired first occurrence" {
    var zone = Zone.init("America/New_York").?;
    defer zone.deinit();
    const first = 1793511000; // 2026-11-01 01:30 EDT
    const second = first + std.time.s_per_hour;
    const sunday: model.Command = .{ .save = .{ .hour = 1, .minute = 30, .days = 1 } };
    var state: model.State = .{};
    var now: model.Moment = .{ .unix_s = second, .boot_ms = 0 };
    try state.apply(sunday, now, &zone);
    try std.testing.expect(state.alarms[0].next_s > second);
    now.unix_s = first - 60;
    try std.testing.expect(!(try timerEvent(&state, &zone, now, .CANCELED)).due.any());
    try std.testing.expectEqual(first, state.alarms[0].next_s);
    now.unix_s = first;
    try std.testing.expect((try timerEvent(&state, &zone, now, .SUCCESS)).due.alarms.isSet(0));
    try state.apply(.{ .dismiss = state.alarms[0].id }, now, &zone);
    now.unix_s = second;
    try std.testing.expect(!(try timerEvent(&state, &zone, now, .AGAIN)).due.any());
    now.unix_s = first - 60;
    try std.testing.expect(!(try timerEvent(&state, &zone, now, .CANCELED)).due.any());
    try std.testing.expectEqual(second + 7 * std.time.s_per_day, state.alarms[0].next_s);
}
