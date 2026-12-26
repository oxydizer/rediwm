//! Netpbm pictures: PBM, PGM and PPM, as text (P1 to P3) and binary (P4 to P6).
const std = @import("std");
const Whole = @import("photo.zig").Whole;

pub fn load(a: std.mem.Allocator, bytes: []const u8, limit: usize) !Whole {
    if (bytes.len < 3 or bytes[0] != 'P' or bytes[1] < '1' or bytes[1] > '6') return error.InvalidImage;
    const kind = bytes[1] - '0';
    const binary = kind > 3;
    const bitmap = kind == 1 or kind == 4;
    const channels: usize = if (kind == 3 or kind == 6) 3 else 1;
    var reader: Numbers = .{ .bytes = bytes, .at = 2 };
    const w = try reader.next();
    const h = try reader.next();
    const max: u32 = if (bitmap) 1 else try reader.next();
    if (w == 0 or h == 0 or max == 0 or max > 65535) return error.InvalidImage;
    if (w > 32768 or h > 32768 or @as(u64, w) * h > limit) return error.ImageTooLarge;
    const pixels = try a.alloc(u32, @as(usize, w) * h);
    errdefer a.free(pixels);
    const result: Whole = .{ .pixels = pixels, .w = w, .h = h };

    if (kind == 4) {
        const stride = (@as(usize, w) + 7) / 8;
        const data = try reader.raster(stride * h);
        for (pixels, 0..) |*pixel, index| {
            const x = index % w;
            const black = (data[index / w * stride + x / 8] >> @intCast(7 - x % 8)) & 1 != 0;
            pixel.* = if (black) 0xff000000 else 0xffffffff;
        }
        return result;
    }
    const wide = max > 255;
    const data = if (binary) try reader.raster(pixels.len * channels * (if (wide) @as(usize, 2) else 1)) else "";
    for (pixels, 0..) |*pixel, index| {
        var samples: [3]u32 = undefined;
        for (samples[0..channels], 0..) |*sample, n| {
            const at = index * channels + n;
            const value: u32 = if (!binary)
                (if (bitmap) 1 - try reader.bit() else try reader.next())
            else if (wide)
                std.mem.readInt(u16, data[at * 2 ..][0..2], .big)
            else
                data[at];
            sample.* = (@min(value, max) * 255 + max / 2) / max;
        }
        if (channels == 1) samples = @splat(samples[0]);
        pixel.* = 0xff000000 | samples[0] << 16 | samples[1] << 8 | samples[2];
    }
    return result;
}

const Numbers = struct {
    bytes: []const u8,
    at: usize,

    fn skip(self: *Numbers) void {
        while (self.at < self.bytes.len) : (self.at += 1) {
            if (self.bytes[self.at] == '#') {
                self.at = std.mem.indexOfScalarPos(u8, self.bytes, self.at, '\n') orelse self.bytes.len - 1;
            } else if (!std.ascii.isWhitespace(self.bytes[self.at])) return;
        }
    }

    fn next(self: *Numbers) !u32 {
        self.skip();
        const start = self.at;
        while (self.at < self.bytes.len and std.ascii.isDigit(self.bytes[self.at])) self.at += 1;
        return std.fmt.parseInt(u32, self.bytes[start..self.at], 10) catch error.InvalidImage;
    }

    /// The digits of a text bitmap may stand without spaces between them.
    fn bit(self: *Numbers) !u32 {
        self.skip();
        if (self.at >= self.bytes.len or (self.bytes[self.at] != '0' and self.bytes[self.at] != '1')) return error.InvalidImage;
        self.at += 1;
        return self.bytes[self.at - 1] - '0';
    }

    /// One white space ends the header; then come `len` bytes.
    fn raster(self: *Numbers, len: usize) ![]const u8 {
        if (self.at >= self.bytes.len or !std.ascii.isWhitespace(self.bytes[self.at])) return error.InvalidImage;
        const start = self.at + 1;
        if (len > self.bytes.len - start) return error.InvalidImage;
        return self.bytes[start..][0..len];
    }
};
