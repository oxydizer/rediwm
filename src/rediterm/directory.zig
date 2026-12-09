//! Directory inheritance for a new RediTerm tab.
const std = @import("std");
const c = @import("c");
const proc = @import("../system_monitor/proc.zig");
const tc = @import("../files/terminal/model.zig").c;

pub const Buffer = [4096]u8;

pub fn current(io: std.Io, terminal: *tc.FT, buf: *Buffer) ?[:0]const u8 {
    if (tc.ft_directory_uri(terminal)) |uri| {
        if (decodeLocal(std.mem.span(uri), buf)) |path| {
            if (usable(io, path)) return path;
        }
    }
    const group = tc.ft_foreground_group(terminal);
    const path = proc.cwdInGroup(group, tc.ft_leader_pid(terminal), buf) orelse return null;
    if (!std.fs.path.isAbsolute(path) or !usable(io, path)) return null;
    buf[path.len] = 0;
    return buf[0..path.len :0];
}

pub fn usable(io: std.Io, path: []const u8) bool {
    const dir = std.Io.Dir.cwd();
    const info = dir.statFile(io, path, .{}) catch return false;
    if (info.kind != .directory) return false;
    dir.access(io, path, .{ .execute = true }) catch return false;
    return true;
}

fn localHost(name: []const u8) bool {
    if (name.len == 0 or std.ascii.eqlIgnoreCase(name, "localhost")) return true;
    var hostname: [256]u8 = @splat(0);
    if (c.gethostname(&hostname, hostname.len) != 0) return false;
    return std.ascii.eqlIgnoreCase(name, std.mem.sliceTo(&hostname, 0));
}

fn decodeLocal(uri: []const u8, buf: *Buffer) ?[:0]const u8 {
    const parsed = std.Uri.parse(uri) catch return null;
    if (!std.ascii.eqlIgnoreCase(parsed.scheme, "file") or parsed.user != null or parsed.password != null or
        parsed.port != null or parsed.query != null or parsed.fragment != null) return null;
    if (parsed.host) |hostname| switch (hostname) {
        .raw, .percent_encoded => |name| if (!localHost(name)) return null,
    };
    const encoded = switch (parsed.path) {
        .raw, .percent_encoded => |value| value,
    };
    if (encoded.len == 0 or encoded[0] != '/') return null;
    var i: usize = 0;
    var len: usize = 0;
    while (i < encoded.len) : (i += 1) {
        const byte = if (encoded[i] == '%') blk: {
            if (i + 2 >= encoded.len) return null;
            const high = std.fmt.charToDigit(encoded[i + 1], 16) catch return null;
            const low = std.fmt.charToDigit(encoded[i + 2], 16) catch return null;
            i += 2;
            break :blk high * 16 + low;
        } else encoded[i];
        if (byte == 0 or len == buf.len - 1) return null;
        buf[len] = byte;
        len += 1;
    }
    buf[len] = 0;
    return buf[0..len :0];
}
