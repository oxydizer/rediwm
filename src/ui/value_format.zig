const std = @import("std");
const c = @import("c_gfx");

pub var time_format: [:0]const u8 = "%l:%M %p";

pub fn formatSize(bytes: i64, buf: []u8) []const u8 {
    if (bytes < 0) return "—";
    if (bytes < 1024) {
        return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "—";
    }
    const kb = @as(f64, @floatFromInt(bytes)) / 1024.0;
    if (kb < 1024.0) {
        return std.fmt.bufPrint(buf, "{d:.1} KB", .{kb}) catch "—";
    }
    const mb = kb / 1024.0;
    if (mb < 1024.0) {
        return std.fmt.bufPrint(buf, "{d:.1} MB", .{mb}) catch "—";
    }
    const gb = mb / 1024.0;
    if (gb < 1024.0) {
        return std.fmt.bufPrint(buf, "{d:.1} GB", .{gb}) catch "—";
    }
    const tb = gb / 1024.0;
    return std.fmt.bufPrint(buf, "{d:.1} TB", .{tb}) catch "—";
}

pub fn dateTime(timestamp: i64, buf: []u8, format: [:0]const u8) []const u8 {
    var seconds: c.time_t = @intCast(timestamp);
    var tm: c.struct_tm = undefined;
    if (c.localtime_r(&seconds, &tm) == null) return @import("i18n").tr("Unavailable");
    const date_len = c.strftime(buf.ptr, buf.len, "%Y-%m-%d ", &tm);
    if (date_len == 0) return @import("i18n").tr("Unavailable");
    var time_buf: [64]u8 = undefined;
    const time_len = c.strftime(&time_buf, time_buf.len, format, &tm);
    if (time_len == 0) return @import("i18n").tr("Unavailable");
    const time = std.mem.trimStart(u8, time_buf[0..time_len], " ");
    if (date_len + time.len > buf.len) return @import("i18n").tr("Unavailable");
    @memcpy(buf[date_len..][0..time.len], time);
    return buf[0 .. date_len + time.len];
}
