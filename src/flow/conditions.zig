//! The event gates the whole group. Within the group AND binds tighter
//! than OR, and short-circuiting avoids unnecessary desktop queries.
const std = @import("std");
const kit = @import("app_kit");
const tr = kit.i18n.tr;
const rules = @import("rules.zig");
const ipc = @import("../app_ipc.zig");
const eq = @import("../utility.zig").eq;

pub const limit = 8;
pub const Kind = enum {
    weekday,
    time_range,
    application,
    wifi,

    pub fn label(self: Kind) []const u8 {
        return switch (self) {
            .weekday => tr("Day of week"),
            .time_range => tr("Time range"),
            .application => tr("App is running"),
            .wifi => tr("Wi-Fi network"),
        };
    }
    pub fn hint(self: Kind) []const u8 {
        return switch (self) {
            .weekday => "",
            .time_range => "09:00-17:00",
            .application => tr("App ID"),
            .wifi => tr("Network name"),
        };
    }
};

pub const days = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };
pub const Join = enum { all, any };
pub const Condition = struct {
    kind: Kind,
    value: []const u8,
    negate: bool = false,
    join: Join = .all,

    pub fn validate(self: Condition) !void {
        if (!rules.valid(self.value) or self.value.len == 0) return error.MissingConditionValue;
        switch (self.kind) {
            .weekday => if (dayIndex(self.value) == null) return error.InvalidWeekday,
            .time_range => _ = try range(self.value),
            .wifi => if (self.value.len > 32) return error.InvalidNetworkName,
            .application => {},
        }
    }
};
pub fn dayIndex(value: []const u8) ?usize {
    for (days, 0..) |day, i| if (eq(day, value)) return i;
    return null;
}

const Range = struct {
    start: u16,
    end: u16,

    pub fn contains(self: Range, minute: u16) bool {
        if (self.start < self.end) return minute >= self.start and minute < self.end;
        return minute >= self.start or minute < self.end;
    }
};

pub fn range(text: []const u8) !Range {
    if (text.len != 11 or text[5] != '-') return error.InvalidTimeRange;
    const start = rules.timeOfDay(text[0..5]) catch return error.InvalidTimeRange;
    const end = rules.timeOfDay(text[6..]) catch return error.InvalidTimeRange;
    if (start == end) return error.InvalidTimeRange;
    return .{ .start = start, .end = end };
}

extern fn rediflow_wifi_matches(name: [*]const u8, length: usize) c_int;

fn running(env: std.process.Environ, app: []const u8) !bool {
    const fd = try ipc.desktop(env);
    defer _ = kit.c.close(fd);
    try ipc.request(fd, "windows", struct {}{});
    const a = std.heap.c_allocator;
    const buffer = try a.alloc(u8, rules.max_file);
    defer a.free(buffer);
    const Reply = struct { Ok: struct { Windows: []const struct { app_id: ?[]const u8 = null } } };
    const response = try std.json.parseFromSlice(Reply, a, try ipc.reply(fd, buffer), .{ .ignore_unknown_fields = true });
    defer response.deinit();
    for (response.value.Ok.Windows) |window| if (eq(window.app_id orelse "", app)) return true;
    return false;
}

pub fn matches(list: []const Condition, env: std.process.Environ, weekday: usize, minute: u16) !bool {
    var result = true;
    for (list, 0..) |condition, i| {
        if (i != 0 and condition.join == .any) {
            if (result) return true;
        } else if (!result) continue;
        const value = condition.value;
        const met = switch (condition.kind) {
            .weekday => dayIndex(value) == weekday,
            .time_range => (try range(value)).contains(minute),
            .application => try running(env, value),
            .wifi => switch (rediflow_wifi_matches(value.ptr, value.len)) {
                0 => false,
                1 => true,
                else => return error.NetworkUnavailable,
            },
        };
        result = met != condition.negate;
    }
    return result;
}
