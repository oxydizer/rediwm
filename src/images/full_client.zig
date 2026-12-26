//! Whole pictures from the isolated image worker, for the compositor: wallpapers
//! and clipboard previews.
const std = @import("std");
const png = @import("../png.zig");
const worker = @import("svg_client.zig");
const wire = @import("svg_protocol.zig");
const c = std.c;

/// Per edge, as a texture can be no larger.
pub const max_edge = 16384;
pub const max_pixels = wire.max_full_pixels;

/// Premultiplied 0xAARRGGBB pixels of the JPEG, PNG or still WebP open at `fd`,
/// chosen by content. The caller owns `pixels`. Call from a worker thread.
pub fn decode(allocator: std.mem.Allocator, io: std.Io, fd: std.posix.fd_t, limit: usize) !png.Image {
    var first: [12]u8 = undefined;
    const count = c.pread(fd, &first, first.len, 0);
    if (count <= 0) return error.InvalidImage;
    const format = wire.Format.sniff(first[0..@intCast(count)]) orelse return error.UnsupportedImage;
    if (!format.photo()) return error.UnsupportedImage;

    const result = try worker.loadFull(allocator, io, fd, format, limit);
    const pixels = result.pixels;
    errdefer allocator.free(pixels);
    const size = result.header.raster;
    if (size.width > max_edge or size.height > max_edge) return error.ImageTooLarge;
    const has_alpha = for (pixels) |pixel| {
        if (pixel >> 24 != 0xff) break true;
    } else false;
    return .{ .width = @intCast(size.width), .height = @intCast(size.height), .pixels = pixels, .has_alpha = has_alpha };
}

/// `decode` for bytes already in memory.
pub fn decodeBytes(allocator: std.mem.Allocator, io: std.Io, bytes: []const u8, limit: usize) !png.Image {
    const fd = c.memfd_create("rediwm-image-source", std.os.linux.MFD.CLOEXEC);
    if (fd < 0) return error.SystemResources;
    defer _ = c.close(fd);
    var offset: usize = 0;
    while (offset < bytes.len) {
        const n = c.write(fd, bytes[offset..].ptr, bytes.len - offset);
        if (n <= 0) return error.SystemResources;
        offset += @intCast(n);
    }
    return decode(allocator, io, fd, limit);
}
