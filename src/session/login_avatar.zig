//! An account's picture for the login and lock screens. The file belongs to
//! someone else, so its size is bounded before anything decodes it.
const std = @import("std");
const png = @import("../png.zig");

pub fn load(a: std.mem.Allocator, io: std.Io, user: []const u8, home: []const u8) ?png.Image {
    var path: [4352]u8 = undefined;
    if (home.len > 0) for ([_][]const u8{ ".face", ".face.png" }) |file| {
        const candidate = std.fmt.bufPrint(&path, "{s}/{s}", .{ home, file }) catch continue;
        if (read(a, io, candidate)) |image| return image;
    };
    // Home directories are usually private to their owner; AccountsService
    // pictures are the ones a greeter can normally read.
    const candidate = std.fmt.bufPrint(&path, "/var/lib/AccountsService/icons/{s}", .{user}) catch return null;
    return read(a, io, candidate);
}

fn read(a: std.mem.Allocator, io: std.Io, path: []const u8) ?png.Image {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(4 * 1024 * 1024)) catch return null;
    defer a.free(bytes);
    // Bound decoded allocation as well as file size before using the PNG decoder.
    if (bytes.len < 24 or !std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) return null;
    if (std.mem.readInt(u32, bytes[16..20], .big) > 2048 or std.mem.readInt(u32, bytes[20..24], .big) > 2048) return null;
    return png.decode(a, bytes) catch null;
}
