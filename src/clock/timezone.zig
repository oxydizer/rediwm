//! One handle per displayed zone. All conversions are local to the handle,
//! even while an alarm and the window follow different clocks.
const std = @import("std");
const c = @import("c_gfx");
const zones = @import("config").zones;
const settings = @import("app_kit").settings;

const TimeZone = opaque {};
const TimeType = enum(c_int) { standard, daylight, universal };

extern fn g_time_zone_new_identifier(identifier: [*:0]const u8) ?*TimeZone;
extern fn g_time_zone_new_utc() *TimeZone;
extern fn g_time_zone_new_local() *TimeZone;
extern fn g_time_zone_unref(zone: *TimeZone) void;
extern fn g_time_zone_find_interval(zone: *TimeZone, kind: TimeType, instant: i64) c_int;
extern fn g_time_zone_adjust_time(zone: *TimeZone, kind: TimeType, instant: *i64) c_int;
extern fn g_time_zone_get_offset(zone: *TimeZone, interval: c_int) i32;
extern fn g_time_zone_get_abbreviation(zone: *TimeZone, interval: c_int) [*:0]const u8;
extern fn g_time_zone_get_identifier(zone: *TimeZone) [*:0]const u8;

pub const Zone = struct {
    handle: *TimeZone,

    pub fn init(id: []const u8) ?Zone {
        if (std.mem.eql(u8, id, "UTC")) return .{ .handle = g_time_zone_new_utc() };
        if (!zones.validId(id)) return null;
        var name: [zones.max_id_len + 1]u8 = undefined;
        const terminated = std.fmt.bufPrintSentinel(&name, "{s}", .{id}, 0) catch return null;
        return .{ .handle = g_time_zone_new_identifier(terminated.ptr) orelse return null };
    }

    pub fn local() Zone {
        return init(settings.timezone()) orelse .{ .handle = g_time_zone_new_local() };
    }

    pub fn deinit(self: Zone) void {
        g_time_zone_unref(self.handle);
    }

    pub fn identifier(self: Zone) []const u8 {
        return std.mem.span(g_time_zone_get_identifier(self.handle));
    }

    pub fn offset(self: Zone, unix_seconds: i64) i32 {
        const index = g_time_zone_find_interval(self.handle, .universal, unix_seconds);
        return g_time_zone_get_offset(self.handle, index);
    }

    pub fn abbreviation(self: Zone, unix_seconds: i64) []const u8 {
        const index = g_time_zone_find_interval(self.handle, .universal, unix_seconds);
        return std.mem.span(g_time_zone_get_abbreviation(self.handle, index));
    }

    pub fn civil(self: Zone, unix_seconds: i64) ?c.struct_tm {
        const shifted: c.time_t = @intCast(unix_seconds + self.offset(unix_seconds));
        var result: c.struct_tm = undefined;
        if (c.gmtime_r(&shifted, &result) == null) return null;
        return result;
    }

    /// Input is local calendar time measured from the local Unix epoch.
    /// In gaps GLib advances to the next valid second. In folds use the
    /// earlier occurrence, regardless of which offset was daylight time.
    pub fn resolve(self: Zone, local_seconds: i64) i64 {
        var first: i64 = std.math.maxInt(i64);
        for ([_]TimeType{ .standard, .daylight }) |kind| {
            var adjusted = local_seconds;
            const index = g_time_zone_adjust_time(self.handle, kind, &adjusted);
            first = @min(first, adjusted - g_time_zone_get_offset(self.handle, index));
        }
        return first;
    }
};
