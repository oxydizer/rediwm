//! Premultiplied ARGB layers and source-over blend modes.
const std = @import("std");

pub const Id = u64;
pub const BlendMode = enum { normal, multiply, screen, overlay, darken, lighten };
pub const max_name_bytes = 64;

pub const Label = struct {
    bytes: [max_name_bytes]u8 = @splat(0),
    len: u8 = 0,

    pub fn init(value: []const u8) !Label {
        if (value.len == 0 or value.len > max_name_bytes or std.mem.indexOfScalar(u8, value, 0) != null or !std.unicode.utf8ValidateSlice(value))
            return error.InvalidName;
        var result: Label = .{};
        @memcpy(result.bytes[0..value.len], value);
        result.len = @intCast(value.len);
        return result;
    }

    pub fn get(self: *const Label) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Layer = struct {
    id: Id,
    name: Label,
    visible: bool = true,
    locked: bool = false,
    opacity: u8 = 255,
    blend_mode: BlendMode = .normal,
    pixels: []u32,

    pub fn label(self: *const Layer) []const u8 {
        return self.name.get();
    }

    pub fn editable(self: *const Layer) bool {
        return self.visible and !self.locked;
    }
};

pub fn alpha(pixel: u32) u32 {
    return pixel >> 24;
}

fn mul255(x: u32, y: u32) u32 {
    return (x * y + 127) / 255;
}

/// Convert straight ARGB to premultiplied ARGB.
pub fn premultiply(straight: u32) u32 {
    const a = alpha(straight);
    var pixel: u32 = a << 24;
    inline for (.{ 0, 8, 16 }) |shift|
        pixel |= mul255((straight >> shift) & 255, a) << shift;
    return pixel;
}

/// Multiply all premultiplied channels, including alpha, by opacity.
pub fn scale(pixel: u32, opacity: u8) u32 {
    if (opacity == 255) return pixel;
    var result: u32 = 0;
    inline for (.{ 0, 8, 16, 24 }) |shift|
        result |= mul255((pixel >> shift) & 255, opacity) << shift;
    return result;
}

pub fn erase(pixel: u32, opacity: u8) u32 {
    return scale(pixel, 255 - opacity);
}

fn straightChannel(channel: u32, a: u32) u32 {
    return if (a == 0) 0 else @min(255, (channel * 255 + a / 2) / a);
}

fn channelBlend(back: u32, src: u32, mode: BlendMode) u32 {
    return switch (mode) {
        .normal => src,
        .multiply => mul255(back, src),
        .screen => 255 - mul255(255 - back, 255 - src),
        .overlay => if (back <= 127)
            mul255(2 * back, src)
        else
            255 - mul255(2 * (255 - back), 255 - src),
        .darken => @min(back, src),
        .lighten => @max(back, src),
    };
}

/// Blend premultiplied foreground over backdrop. Non-normal modes operate in
/// straight color space on their overlap, then return premultiplied channels.
pub fn composite(back: u32, src: u32, mode: BlendMode) u32 {
    const sa = alpha(src);
    if (sa == 0) return back;
    const ba = alpha(back);
    if (ba == 0) return src;
    const out_a = sa + mul255(ba, 255 - sa);
    var result = out_a << 24;
    inline for (.{ 0, 8, 16 }) |shift| {
        const bp = (back >> shift) & 255;
        const sp = (src >> shift) & 255;
        const value = if (mode == .normal)
            sp + mul255(bp, 255 - sa)
        else blk: {
            const blended = channelBlend(straightChannel(bp, ba), straightChannel(sp, sa), mode);
            // W3C source-over separable blending. Round the whole term once.
            const numerator = sp * (255 - ba) * 255 + bp * (255 - sa) * 255 + sa * ba * blended;
            break :blk (numerator + 32512) / 65025;
        };
        result |= @min(out_a, value) << shift;
    }
    return result;
}

test "premultiplied compositing and erasing" {
    const t = std.testing;
    try t.expectEqual(@as(u32, 0x80800000), premultiply(0x80ff0000));
    try t.expectEqual(@as(u32, 0xff80007f), composite(0xff0000ff, 0x80800000, .normal));
    try t.expectEqual(@as(u32, 0x40400000), erase(0x80800000, 128));
    try t.expectEqual(@as(u32, 0xff402010), composite(0xff804020, 0xff808080, .multiply));
    try t.expectEqual(@as(u32, 0xffc0a090), composite(0xff804020, 0xff808080, .screen));
    try t.expectEqual(@as(u32, 0xff804020), composite(0xff804020, 0xff808080, .darken));
    try t.expectEqual(@as(u32, 0xff808080), composite(0xff804020, 0xff808080, .lighten));
    try t.expectEqual(@as(u32, 0x80800000), composite(0, 0x80800000, .overlay));
}
