//! The time and date of the login and lock screens, in the user's words.
const std = @import("std");
const c = @import("c");
const i18n = @import("i18n");

pub const Clock = struct {
    time_buf: [32]u8 = @splat(0),
    date_buf: [96]u8 = @splat(0),
    period_buf: [16]u8 = @splat(0),

    pub fn now(clock_24h: bool) Clock {
        var self: Clock = .{};
        var raw = c.time(null);
        var local_time: c.struct_tm = undefined;
        var pattern: [256]u8 = undefined;
        if (c.localtime_r(&raw, &local_time) == null) return self;
        _ = c.strftime(&self.time_buf, self.time_buf.len, if (clock_24h) "%H:%M" else "%l:%M", &local_time);
        if (!clock_24h) _ = c.strftime(&self.period_buf, self.period_buf.len, "%p", &local_time);
        const date_pattern = @import("../date_names.zig").datePattern(&pattern, i18n.trc("date", "%A, %B %-d"), @intCast(local_time.tm_wday), @intCast(local_time.tm_mon)) catch "%A, %B %-d";
        _ = c.strftime(&self.date_buf, self.date_buf.len, date_pattern, &local_time);
        return self;
    }

    pub fn time(self: *const Clock) []const u8 {
        return std.mem.trim(u8, std.mem.sliceTo(&self.time_buf, 0), " ");
    }

    pub fn period(self: *const Clock) []const u8 {
        return std.mem.sliceTo(&self.period_buf, 0);
    }

    pub fn date(self: *const Clock) []const u8 {
        return std.mem.sliceTo(&self.date_buf, 0);
    }
};
