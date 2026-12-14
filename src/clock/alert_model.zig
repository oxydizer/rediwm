//! Scheduling is a pure transition on a snapshot and explicit clock samples.
//! Dates follow the regional time zone. Countdown deadlines are boot times.
const std = @import("std");
const c = @import("c_gfx");
const platform = @import("platform");
const Zone = @import("timezone.zig").Zone;

pub const max_alarms = 24;
pub const max_duration_s = 100 * std.time.s_per_hour - 1;
pub const max_label = 96;
pub const snooze_minutes = 5;
const day_seconds = std.time.s_per_day;

pub const Moment = struct {
    unix_s: i64,
    boot_ms: i64,

    pub fn now() Moment {
        return .{ .unix_s = c.time(null), .boot_ms = platform.clock.bootMs() };
    }
};

pub const Local = struct {
    year: i32,
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
};

pub fn localTime(epoch_s: i64) Local {
    var zone = Zone.local();
    defer zone.deinit();
    const civil = zone.civil(epoch_s) orelse return .{ .year = 0, .month = 0, .day = 0, .hour = 0, .minute = 0 };
    return .{
        .year = civil.tm_year + 1900,
        .month = @intCast(civil.tm_mon + 1),
        .day = @intCast(civil.tm_mday),
        .hour = @intCast(civil.tm_hour),
        .minute = @intCast(civil.tm_min),
    };
}

const Label = struct {
    bytes: [max_label]u8 = @splat(0),

    pub fn jsonStringify(self: Label, output: anytype) !void {
        try output.write(std.mem.sliceTo(&self.bytes, 0));
    }

    pub fn jsonParse(a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Label {
        const input = try std.json.innerParse([]const u8, a, source, options);
        if (input.len > max_label or std.mem.indexOfScalar(u8, input, 0) != null) return error.UnexpectedToken;
        var label: Label = .{};
        @memcpy(label.bytes[0..input.len], input);
        return label;
    }
};

pub const Alarm = struct {
    id: u32 = 0,
    revision: u64 = 0,
    hour: u8 = 0,
    minute: u8 = 0,
    /// Sunday is bit 0. Zero denotes a one-shot alarm.
    days: u8 = 0,
    enabled: bool = true,
    ringing: bool = false,
    next_s: i64 = 0,
    snoozed: bool = false,
    last_day: i64 = -1,
    text: Label = .{},

    pub fn label(self: *const Alarm) []const u8 {
        return std.mem.sliceTo(&self.text.bytes, 0);
    }

    pub fn setLabel(self: *Alarm, value: []const u8) void {
        var len = @min(value.len, max_label);
        while (len > 0 and !std.unicode.utf8ValidateSlice(value[0..len])) len -= 1;
        self.text = .{};
        @memcpy(self.text.bytes[0..len], value[0..len]);
    }

    pub fn valid(self: *const Alarm) bool {
        return self.hour < 24 and self.minute < 60 and self.days < 128 and std.unicode.utf8ValidateSlice(self.label());
    }
};

fn date(zone: *Zone, unix_s: i64) i64 {
    return @divFloor(unix_s + zone.offset(unix_s), day_seconds);
}

/// Compare local days, not UTC instants separated by 24 hours. The zone
/// resolves gaps to the transition and ambiguous times to their first copy.
fn following(zone: *Zone, alarm: Alarm, now_s: i64) i64 {
    const today = date(zone, now_s);
    var day = @max(today, alarm.last_day + 1);
    const start = day;
    while (day <= start + 7) : (day += 1) {
        const weekday: u3 = @intCast(@mod(day + 4, 7)); // the epoch was a Thursday
        if (alarm.days != 0 and alarm.days & (@as(u8, 1) << weekday) == 0) continue;
        const nominal = day * day_seconds + @as(i64, alarm.hour) * std.time.s_per_hour +
            @as(i64, alarm.minute) * std.time.s_per_min;
        const occurrence = zone.resolve(nominal);
        if (occurrence > now_s) return occurrence;
    }
    return 0;
}

pub fn nextAlarm(alarm: Alarm, now_s: i64) i64 {
    var zone = Zone.local();
    defer zone.deinit();
    return following(&zone, alarm, now_s);
}

pub const Timer = struct {
    mode: enum { idle, running, paused, done } = .idle,
    duration_s: u32 = 0,
    deadline_ms: i64 = 0,
    paused_ms: i64 = 0,
    // Only populated on disk. Boot deadlines cannot cross a display session.
    session: u64 = 0,

    pub fn remainingMs(self: Timer) i64 {
        return self.remainingAt(platform.clock.bootMs());
    }

    fn remainingAt(self: Timer, now_ms: i64) i64 {
        return switch (self.mode) {
            .running => @max(0, self.deadline_ms - now_ms),
            .paused => self.paused_ms,
            .idle, .done => 0,
        };
    }

    pub fn valid(self: Timer) bool {
        const maximum = @as(i64, self.duration_s) * std.time.ms_per_s;
        return self.duration_s <= max_duration_s and self.paused_ms >= 0 and self.paused_ms <= maximum and
            self.deadline_ms >= 0 and self.deadline_ms <= @divFloor(std.math.maxInt(i64), std.time.ns_per_ms) and
            (self.mode == .idle or self.duration_s != 0) and (self.mode != .running or self.remainingMs() <= maximum);
    }
};

pub const Command = union(enum) {
    start: u32,
    pause,
    resume_timer,
    reset,
    restart,
    dismiss_timer,
    save: Alarm,
    remove: u32,
    snooze: u32,
    dismiss: u32,
    chime: bool,

    pub fn isTimer(self: Command) bool {
        return switch (self) {
            .start, .pause, .resume_timer, .reset, .restart, .dismiss_timer => true,
            else => false,
        };
    }
};

pub const State = struct {
    timer: Timer = .{},
    next_id: u32 = 1,
    count: usize = 0,
    alarms: [max_alarms]Alarm = @splat(.{}),
    chime: bool = false,

    pub fn index(self: *const State, id: u32) ?usize {
        for (self.alarms[0..self.count], 0..) |alarm, i| {
            if (alarm.id == id) return i;
        }
        return null;
    }

    /// An editor in a second window can still refer to a deleted alarm.
    /// Persist the next ID, reserving zero for a new alarm and the countdown.
    fn newId(self: *State) u32 {
        while (self.next_id == 0 or self.index(self.next_id) != null) self.next_id +%= 1;
        defer self.next_id +%= 1;
        return self.next_id;
    }

    pub fn apply(self: *State, command: Command, now: Moment, zone: *Zone) !void {
        const timer = &self.timer;
        switch (command) {
            .start, .restart => {
                const seconds = if (command == .start) command.start else timer.duration_s;
                if (seconds == 0 or seconds > max_duration_s) return error.BadDuration;
                timer.* = .{
                    .mode = .running,
                    .duration_s = seconds,
                    .deadline_ms = now.boot_ms + @as(i64, seconds) * std.time.ms_per_s,
                };
            },
            .pause => {
                if (timer.mode != .running) return error.NotRunning;
                timer.paused_ms = timer.remainingAt(now.boot_ms);
                timer.mode = .paused;
            },
            .resume_timer => {
                if (timer.mode != .paused) return error.NotPaused;
                timer.deadline_ms = now.boot_ms + timer.paused_ms;
                timer.mode = .running;
            },
            .reset, .dismiss_timer => {
                if (command == .dismiss_timer and timer.mode != .done) return error.NotRinging;
                timer.* = .{ .duration_s = timer.duration_s };
            },
            .save => |input| {
                if (!input.valid()) return error.InvalidAlarm;
                const creating = input.id == 0;
                const slot = if (creating) self.count else self.index(input.id) orelse return error.UnknownAlarm;
                if (slot >= max_alarms) return error.AlarmLimit;
                if (!creating and self.alarms[slot].revision != input.revision) return error.StaleAlarm;
                var alarm: Alarm = .{
                    .revision = if (creating) 1 else input.revision +% 1,
                    .id = if (creating) self.newId() else input.id,
                    .hour = input.hour,
                    .minute = input.minute,
                    .days = input.days,
                    .enabled = input.enabled,
                    .text = input.text,
                };
                if (alarm.enabled) alarm.next_s = following(zone, alarm, now.unix_s);
                self.alarms[slot] = alarm;
                if (creating) self.count += 1;
            },
            .remove => |id| {
                const slot = self.index(id) orelse return error.UnknownAlarm;
                self.count -= 1;
                std.mem.copyForwards(Alarm, self.alarms[slot..self.count], self.alarms[slot + 1 .. self.count + 1]);
                self.alarms[self.count] = .{};
            },
            .snooze, .dismiss => |id| {
                const alarm = &self.alarms[self.index(id) orelse return error.UnknownAlarm];
                if (!alarm.ringing) return error.NotRinging;
                alarm.ringing = false;
                if (command == .snooze) {
                    alarm.enabled = true;
                    alarm.snoozed = true;
                    alarm.next_s = now.unix_s + snooze_minutes * std.time.s_per_min;
                }
            },
            .chime => |enabled| self.chime = enabled,
        }
    }

    pub fn refreshZone(self: *State, now: Moment, zone: *Zone) void {
        for (self.alarms[0..self.count]) |*alarm| {
            if (alarm.enabled and !alarm.snoozed) alarm.next_s = following(zone, alarm.*, now.unix_s);
        }
    }

    pub fn nextWallDeadline(self: *const State) ?i64 {
        var deadline: ?i64 = null;
        for (self.alarms[0..self.count]) |alarm| {
            if (alarm.next_s > 0) deadline = @min(deadline orelse alarm.next_s, alarm.next_s);
        }
        return deadline;
    }

    pub const Due = struct {
        timer: bool = false,
        alarms: std.StaticBitSet(max_alarms) = .empty,

        pub fn any(self: Due) bool {
            return self.timer or self.alarms.count() > 0;
        }
    };

    pub fn advance(self: *State, now: Moment, zone: *Zone) Due {
        var due: Due = .{};
        if (self.timer.mode == .running and self.timer.deadline_ms <= now.boot_ms) {
            self.timer.mode = .done;
            due.timer = true;
        }
        for (self.alarms[0..self.count], 0..) |*alarm, i| {
            if (alarm.next_s <= 0 or alarm.next_s > now.unix_s) continue;
            if (!alarm.snoozed) alarm.last_day = date(zone, alarm.next_s);
            alarm.snoozed = false;
            alarm.ringing = true;
            if (alarm.days == 0) alarm.enabled = false;
            alarm.next_s = if (alarm.enabled) following(zone, alarm.*, now.unix_s) else 0;
            due.alarms.set(i);
        }
        return due;
    }
};

test {
    _ = @import("alert_model_tests.zig");
}
