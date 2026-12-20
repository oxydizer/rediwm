//! Private, local pipe between the image clients and their SVG decoder.
//! Headers are little-endian. Pixel words are native premultiplied ARGB32;
//! the worker and the receiving app always run on the same machine.
const std = @import("std");
const svg = @import("../ui/svg.zig");
pub const Size = svg.Size;
pub const max_pixels = svg.max_pixels;
pub const max_input_bytes = 16 << 20;
pub const header_len = 20;
pub const Exit = enum(u8) { success = 0, bad_image = 1, unavailable = 3, too_large = 4 };

pub const Header = struct {
    source: Size,
    raster: Size,

    pub fn encode(self: Header) [header_len]u8 {
        var bytes: [header_len]u8 = undefined;
        bytes[0..4].* = "RSV1".*;
        std.mem.writeInt(u32, bytes[4..8], self.source.width, .little);
        std.mem.writeInt(u32, bytes[8..12], self.source.height, .little);
        std.mem.writeInt(u32, bytes[12..16], self.raster.width, .little);
        std.mem.writeInt(u32, bytes[16..20], self.raster.height, .little);
        return bytes;
    }

    pub fn parse(bytes: []const u8, box: ?Size, limit: usize) !Header {
        if (bytes.len < header_len or !std.mem.eql(u8, bytes[0..4], "RSV1")) return error.InvalidImage;
        const source: Size = .{
            .width = std.mem.readInt(u32, bytes[4..8], .little),
            .height = std.mem.readInt(u32, bytes[8..12], .little),
        };
        const raster: Size = .{
            .width = std.mem.readInt(u32, bytes[12..16], .little),
            .height = std.mem.readInt(u32, bytes[16..20], .little),
        };
        if ((source.pixelCount() orelse return error.InvalidImage) > limit) return error.ImageTooLarge;
        const want = fit(source, box);
        if (raster.width != want.width or raster.height != want.height) return error.InvalidImage;
        if (bytes.len != header_len + 4 * (raster.pixelCount() orelse return error.InvalidImage))
            return error.InvalidImage;
        return .{ .source = source, .raster = raster };
    }
};

pub fn fit(source: Size, box: ?Size) Size {
    const bounds = box orelse return source;
    const sw: f64 = @floatFromInt(source.width);
    const sh: f64 = @floatFromInt(source.height);
    const scale = @min(1, @min(@as(f64, @floatFromInt(bounds.width)) / sw, @as(f64, @floatFromInt(bounds.height)) / sh));
    return .{
        .width = @max(1, @as(u32, @intFromFloat(@round(sw * scale)))),
        .height = @max(1, @as(u32, @intFromFloat(@round(sh * scale)))),
    };
}

test "SVG pipe preserves source size and rejects incomplete pixels" {
    const src: Size = .{ .width = 8, .height = 4 };
    const bounds: Size = .{ .width = 4, .height = 4 };
    const header = Header{ .source = src, .raster = fit(src, bounds) };
    var packet: [header_len + 32]u8 = @splat(0);
    packet[0..header_len].* = header.encode();
    try std.testing.expectEqual(header, try Header.parse(&packet, bounds, max_pixels));
    try std.testing.expectError(error.InvalidImage, Header.parse(packet[0 .. packet.len - 1], bounds, max_pixels));
    try std.testing.expectError(error.InvalidImage, Header.parse(&packet, null, max_pixels));
    try std.testing.expectError(error.ImageTooLarge, Header.parse(&packet, bounds, 30));
}
