const std = @import("std");

pub fn appIdentity(raw: []const u8) []const u8 {
    const base = "com.transmissionbt.transmission";
    if (std.mem.startsWith(u8, raw, base ++ "_")) {
        var parts = std.mem.splitScalar(u8, raw[base.len + 1 ..], '_');
        const first = parts.next() orelse return raw;
        const second = parts.next() orelse return raw;
        if (first.len == 0 or second.len == 0 or parts.next() != null) return raw;
        for (first) |char| if (!std.ascii.isDigit(char)) return raw;
        for (second) |char| if (!std.ascii.isDigit(char)) return raw;
        return base;
    }
    return raw;
}
