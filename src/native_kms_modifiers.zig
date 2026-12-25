//! Decode the DRM IN_FORMATS UAPI without trusting offsets or alignment.
//! Only explicitly known, uncompressed AMD 2D tiles are probe candidates.
const std = @import("std");
const endian = @import("builtin").cpu.arch.endian();

fn read(comptime T: type, bytes: []const u8, offset: usize) T {
    return std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], endian);
}

pub const Blob = struct {
    data: []const u8,
    formats: usize,
    formats_offset: usize,
    modifiers: usize,
    modifiers_offset: usize,

    pub fn parse(data: []const u8) ?Blob {
        if (data.len < 24 or read(u32, data, 0) != 1 or read(u32, data, 4) != 0) return null;
        const result: Blob = .{
            .data = data,
            .formats = read(u32, data, 8),
            .formats_offset = read(u32, data, 12),
            .modifiers = read(u32, data, 16),
            .modifiers_offset = read(u32, data, 20),
        };
        if (result.formats_offset < 24 or result.modifiers_offset < 24 or
            result.formats_offset > data.len or result.modifiers_offset > data.len or
            result.formats > (data.len - result.formats_offset) / 4 or
            result.modifiers > (data.len - result.modifiers_offset) / 24) return null;
        const format_end = result.formats_offset + result.formats * 4;
        const modifier_end = result.modifiers_offset + result.modifiers * 24;
        if (result.formats_offset < modifier_end and result.modifiers_offset < format_end) return null;
        return result;
    }

    pub fn format(self: Blob, index: usize) u32 {
        return read(u32, self.data, self.formats_offset + index * 4);
    }

    pub fn modifier(self: Blob, index: usize) u64 {
        return read(u64, self.data, self.modifiers_offset + index * 24 + 16);
    }

    pub fn supports(self: Blob, index: usize, fourcc: u32) bool {
        const base = self.modifiers_offset + index * 24;
        const bits = read(u64, self.data, base);
        const offset = read(u32, self.data, base + 8);
        if (read(u32, self.data, base + 12) != 0 or offset >= self.formats) return false;
        for (0..@min(64, self.formats - offset)) |bit| {
            if (bits & (@as(u64, 1) << @intCast(bit)) != 0 and self.format(offset + bit) == fourcc) return true;
        }
        return false;
    }
};

pub fn uncompressedAmdTile(modifier: u64) bool {
    // DRM_FORMAT_MOD_VENDOR_AMD, tile version, swizzle, DCC bits and
    // reserved bits from drm_fourcc.h. Keep XOR/layout metadata intact.
    if (modifier >> 56 != 2 or modifier & 0x1fe000 != 0 or (modifier >> 36) & 0xfffff != 0) return false;
    const version = modifier & 0xff;
    const tile = (modifier >> 8) & 31;
    return switch (version) {
        1...4 => switch (tile) {
            9, 10, 22, 25, 26, 27 => true,
            31 => version == 4,
            else => false,
        },
        5 => tile >= 1 and tile <= 4,
        else => false,
    };
}

test "offset format masks and bounds" {
    var bytes: [24 + 4 * 66 + 24]u8 = @splat(0);
    const modifier_at = 24 + 4 * 66;
    std.mem.writeInt(u32, bytes[0..4], 1, endian);
    std.mem.writeInt(u32, bytes[8..12], 66, endian);
    std.mem.writeInt(u32, bytes[12..16], 24, endian);
    std.mem.writeInt(u32, bytes[16..20], 1, endian);
    std.mem.writeInt(u32, bytes[20..24], modifier_at, endian);
    std.mem.writeInt(u32, bytes[24 + 4 * 65 ..][0..4], 0x34325258, endian);
    std.mem.writeInt(u64, bytes[modifier_at..][0..8], 2, endian);
    std.mem.writeInt(u32, bytes[modifier_at + 8 ..][0..4], 64, endian);
    std.mem.writeInt(u64, bytes[modifier_at + 16 ..][0..8], 0x0200000000001a01, endian);
    const blob = Blob.parse(&bytes).?;
    try std.testing.expect(blob.supports(0, 0x34325258));
    try std.testing.expect(!blob.supports(0, 0x34325241));
    try std.testing.expectEqual(@as(u64, 0x0200000000001a01), blob.modifier(0));
    try std.testing.expect(Blob.parse(bytes[0 .. bytes.len - 1]) == null);
    std.mem.writeInt(u32, bytes[20..24], 24, endian);
    try std.testing.expect(Blob.parse(&bytes) == null);
}

test "uncompressed AMD only" {
    try std.testing.expect(uncompressedAmdTile(0x0200000000201a01));
    try std.testing.expect(!uncompressedAmdTile(0x0200000000203a01));
    try std.testing.expect(!uncompressedAmdTile(0x0200000000000001));
    try std.testing.expect(!uncompressedAmdTile(0));
    try std.testing.expect(!uncompressedAmdTile(0x0100000000001a01));
}

// Only explicit LINEAR or a known uncompressed AMD layout is eligible.
pub fn parseRequest(value: []const u8) ?u64 {
    if (std.mem.eql(u8, value, "linear")) return 0;
    if (!std.mem.startsWith(u8, value, "0x")) return null;
    const mod = std.fmt.parseInt(u64, value[2..], 16) catch return null;
    return if (uncompressedAmdTile(mod)) mod else null;
}

test "explicit requests reject implicit and compressed modifiers" {
    try std.testing.expectEqual(@as(?u64, 0), parseRequest("linear"));
    try std.testing.expectEqual(@as(?u64, 0x0200000000401901), parseRequest("0x0200000000401901"));
    try std.testing.expectEqual(@as(?u64, 0x0200000000000901), parseRequest("0x0200000000000901"));
    try std.testing.expect(parseRequest("0x0200000000403901") == null);
    try std.testing.expect(parseRequest("0x0") == null);
    try std.testing.expect(parseRequest("auto") == null);
}
