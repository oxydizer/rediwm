//! Private, local pipe between the image clients and their isolated image decoder.
//! Headers are little-endian. Pixel words are native premultiplied ARGB32;
//! the worker and the receiving app always run on the same machine.
const std = @import("std");
pub const max_edge = 32768;
pub const max_pixels = 32 * 1024 * 1024;
/// JPEG and PNG reduce while decoding, so a source may be larger than any raster.
pub const max_reduced_pixels = 128 * 1024 * 1024;
/// The most a caller may ask for at full size, as wallpapers do: about 400 MiB.
pub const max_full_pixels = 100 * 1024 * 1024;

// Keep the wire format independent of the renderer module: apps already
// import that module through shared UI, but the decode client needs no SVG ABI.
pub const Size = struct {
    width: u32,
    height: u32,

    pub fn pixelCount(self: Size) ?usize {
        if (self.width == 0 or self.height == 0 or self.width > max_edge or self.height > max_edge) return null;
        const count = self.area();
        return if (count <= max_pixels) @intCast(count) else null;
    }

    pub fn area(self: Size) u64 {
        return @as(u64, self.width) * self.height;
    }
};
/// The input is mapped, not copied. An SVG is parsed into a tree many times its size.
pub const max_input_bytes = 1 << 30;
pub const max_svg_bytes = 16 << 20;
pub const header_len = 20;
pub const Format = enum {
    svg,
    /// An SVG drawn to fill the box, centered, however small its own size is. The
    /// answer gives the box as the source.
    svg_icon,
    webp,
    bmp,
    gif,
    tiff,
    jpeg,
    png,
    ico,
    pnm,
    heif,

    /// Formats of wallpapers, which may be larger at full size.
    pub fn photo(self: Format) bool {
        return self == .jpeg or self == .png or self == .webp;
    }

    /// Recognizes a file by its first bytes (12 are enough). SVG has none.
    pub fn sniff(header: []const u8) ?Format {
        const starts = std.mem.startsWith;
        if (header.len >= 12 and starts(u8, header, "RIFF") and std.mem.eql(u8, header[8..12], "WEBP")) return .webp;
        if (starts(u8, header, "\xff\xd8\xff")) return .jpeg;
        if (starts(u8, header, "\x89PNG\r\n\x1a\n")) return .png;
        if (starts(u8, header, "GIF87a") or starts(u8, header, "GIF89a")) return .gif;
        if (starts(u8, header, "II*\x00") or starts(u8, header, "MM\x00*")) return .tiff;
        if (starts(u8, header, "II+\x00") or starts(u8, header, "MM\x00+")) return .tiff;
        if (starts(u8, header, "BM")) return .bmp;
        if (header.len >= 6 and (starts(u8, header, "\x00\x00\x01\x00") or starts(u8, header, "\x00\x00\x02\x00")) and header[4] != 0) return .ico;
        if (header.len >= 3 and header[0] == 'P' and header[1] >= '1' and header[1] <= '6' and
            (std.ascii.isWhitespace(header[2]) or header[2] == '#')) return .pnm;
        if (header.len >= 12 and std.mem.eql(u8, header[4..8], "ftyp")) {
            inline for (.{ "heic", "heix", "heim", "heis", "hevc", "hevx", "mif1", "msf1", "avif", "avis" }) |brand| {
                if (std.mem.eql(u8, header[8..12], brand)) return .heif;
            }
        }
        return null;
    }

    /// How long the worker may take. libheif decodes on one thread here.
    pub fn seconds(self: Format, limit: usize, reduced: bool) u32 {
        if (self == .svg_icon) return 2;
        return if (self == .heif or (limit > max_pixels and !reduced)) 20 else 5;
    }

    /// The largest source this format may have when reduced to a box.
    pub fn sourceLimit(self: Format, reduced: bool) usize {
        // JPEG decodes at a fraction, PNG row by row, HEIC usually from its own
        // small preview.
        if ((self == .jpeg or self == .png or self == .heif) and reduced) return max_reduced_pixels;
        return if (self.photo() or self == .heif) max_full_pixels else max_pixels;
    }
};
pub const Exit = enum(u8) { success = 0, bad_image = 1, unavailable = 3, too_large = 4, unsupported_format = 5 };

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
        const header = try parseSizes(bytes, box, limit);
        if (bytes.len != header.packetLen()) return error.InvalidImage;
        return header;
    }

    /// The whole answer: header and pixels.
    pub fn packetLen(self: Header) usize {
        return header_len + 4 * @as(usize, @intCast(self.raster.area()));
    }

    /// `bytes` may be the header alone. The raster is bounded: it is the
    /// source, or fits the box.
    pub fn parseSizes(bytes: []const u8, box: ?Size, limit: usize) !Header {
        if (bytes.len < header_len or !std.mem.eql(u8, bytes[0..4], "RSV1")) return error.InvalidImage;
        const source: Size = .{
            .width = std.mem.readInt(u32, bytes[4..8], .little),
            .height = std.mem.readInt(u32, bytes[8..12], .little),
        };
        const raster: Size = .{
            .width = std.mem.readInt(u32, bytes[12..16], .little),
            .height = std.mem.readInt(u32, bytes[16..20], .little),
        };
        if (source.width == 0 or source.height == 0 or source.width > max_edge or source.height > max_edge)
            return error.InvalidImage;
        if (source.area() > limit) return error.ImageTooLarge;
        const want = fit(source, box);
        if (raster.width != want.width or raster.height != want.height) return error.InvalidImage;
        if (box != null and raster.pixelCount() == null) return error.InvalidImage;
        return .{ .source = source, .raster = raster };
    }
};

pub fn fit(source: Size, box: ?Size) Size {
    const bounds = box orelse return source;
    if (source.width <= bounds.width and source.height <= bounds.height) return source;
    // Integer round-to-nearest keeps validation identical to the native
    // raster backends, including aspect ratios that hit a half-pixel.
    const sw: u64 = source.width;
    const sh: u64 = source.height;
    const bw: u64 = bounds.width;
    const bh: u64 = bounds.height;
    if (bw * sh <= bh * sw) return .{
        .width = bounds.width,
        .height = @max(1, @as(u32, @intCast((sh * bw + sw / 2) / sw))),
    };
    return .{
        .width = @max(1, @as(u32, @intCast((sw * bh + sh / 2) / sh))),
        .height = bounds.height,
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

test "shared image fit rounds half-pixels and never grows a source" {
    const source = Size{ .width = 4, .height = 2 };
    try std.testing.expectEqual(Size{ .width = 3, .height = 2 }, fit(source, .{ .width = 3, .height = 3 }));
    try std.testing.expectEqual(source, fit(source, .{ .width = 10, .height = 10 }));
}
