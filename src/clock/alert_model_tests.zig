const std = @import("std");
const Zone = @import("timezone.zig").Zone;
const model = @import("alert_model.zig");
const Moment = model.Moment;
const State = model.State;
const day_seconds = std.time.s_per_day;

test "a stale editor cannot replace another window's changes or a new alarm" {
    const testing = std.testing;
    var zone = Zone.init("UTC").?;
    defer zone.deinit();
    var state: State = .{};
    const now: Moment = .{ .boot_ms = 1, .unix_s = 1 };
    try state.apply(.{ .save = .{ .hour = 7 } }, now, &zone);
    const draft = state.alarms[0];
    var edited = draft;
    edited.hour = 9;
    try state.apply(.{ .save = edited }, now, &zone);
    try testing.expectError(error.StaleAlarm, state.apply(.{ .save = draft }, now, &zone));
    try state.apply(.{ .remove = draft.id }, now, &zone);
    try state.apply(.{ .save = .{ .hour = 11 } }, now, &zone);
    try testing.expectError(error.UnknownAlarm, state.apply(.{ .save = draft }, now, &zone));
    try testing.expectEqual(11, state.alarms[0].hour);
}

test "countdown measures boot time and pause never consumes time" {
    const testing = std.testing;
    var zone = Zone.init("UTC").?;
    defer zone.deinit();
    var state: State = .{};
    var now: Moment = .{ .boot_ms = 500, .unix_s = 100 };
    try testing.expectError(error.BadDuration, state.apply(.{ .start = 0 }, now, &zone));
    try state.apply(.{ .start = 5 }, now, &zone);
    now.boot_ms += 1250;
    now.unix_s += 400000;
    try testing.expect(!state.advance(now, &zone).any());
    try state.apply(.pause, now, &zone);
    now.boot_ms += 20000;
    try testing.expectEqual(3750, state.timer.paused_ms);
    try state.apply(.resume_timer, now, &zone);
    now.boot_ms += 3750;
    try testing.expect(state.advance(now, &zone).timer);
    try testing.expect(!state.advance(now, &zone).any());
    try state.apply(.restart, now, &zone);
    try testing.expectEqual(5000, state.timer.deadline_ms - now.boot_ms);
    try state.apply(.reset, now, &zone);
    try testing.expectEqual(.idle, state.timer.mode);
}

test "one-shot disables, snoozes once and dismisses" {
    const testing = std.testing;
    var zone = Zone.init("UTC").?;
    defer zone.deinit();
    var state: State = .{};
    var now: Moment = .{ .unix_s = 10, .boot_ms = 0 };
    try state.apply(.{ .save = .{ .minute = 1 } }, now, &zone);
    const alarm = &state.alarms[0];
    now.unix_s = 60;
    try testing.expect(state.advance(now, &zone).any());
    try testing.expect(alarm.ringing and !alarm.enabled and alarm.next_s == 0);
    try state.apply(.{ .snooze = alarm.id }, now, &zone);
    try testing.expect(alarm.enabled and alarm.snoozed);
    try testing.expectEqual(360, alarm.next_s);
    now.unix_s = 360;
    try testing.expect(state.advance(now, &zone).any());
    try state.apply(.{ .dismiss = alarm.id }, now, &zone);
    try testing.expect(!alarm.ringing and alarm.next_s == 0);
}

test "an alarm on Sunday at 01:30 rings once through a fall back and a wall rollback" {
    const testing = std.testing;
    var zone = Zone.init("America/New_York").?;
    defer zone.deinit();
    const first_copy = 1793511000; // Nov 1, 2026 05:30 UTC
    var now: Moment = .{ .unix_s = first_copy - 60, .boot_ms = 0 };
    var state: State = .{};
    try state.apply(.{ .save = .{ .hour = 1, .minute = 30, .days = 1 } }, now, &zone);
    try testing.expectEqual(first_copy, state.alarms[0].next_s);
    now.unix_s = first_copy;
    try testing.expect(state.advance(now, &zone).any());
    now.unix_s -= 120;
    state.refreshZone(now, &zone);
    now.unix_s = first_copy + 3600;
    try testing.expect(!state.advance(now, &zone).any());
    try testing.expectEqual(first_copy + 7 * day_seconds + 3600, state.alarms[0].next_s);
}
