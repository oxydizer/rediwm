//! Editing buffer for RGB or RGBA hex colors.
const std = @import("std");

pub const HexEdit = struct {
    bytes: [9]u8 = undefined,
    len: usize = 0,
    cursor: usize = 0,
    select_all: bool = true,
    invalid: bool = false,

    pub fn text(edit: *const HexEdit) []const u8 {
        return edit.bytes[0..edit.len];
    }

    pub fn erase(edit: *HexEdit, index: usize) void {
        if (index >= edit.len) return;
        std.mem.copyForwards(u8, edit.bytes[index .. edit.len - 1], edit.bytes[index + 1 .. edit.len]);
        edit.len -= 1;
    }

    pub fn insert(edit: *HexEdit, input: []const u8) void {
        const start = if (edit.select_all) 0 else edit.cursor;
        const old_len = if (edit.select_all) 0 else edit.len;
        if (input.len == 0 or old_len + input.len > edit.bytes.len) return;
        for (input, 0..) |char, i| {
            if (!std.ascii.isHex(char) and !(char == '#' and start == 0 and i == 0)) return;
        }
        std.mem.copyBackwards(u8, edit.bytes[start + input.len .. old_len + input.len], edit.bytes[start..old_len]);
        for (input, edit.bytes[start..][0..input.len]) |char, *dest| dest.* = std.ascii.toUpper(char);
        edit.len = old_len + input.len;
        edit.cursor = start + input.len;
        edit.select_all = false;
        edit.invalid = false;
    }

    pub fn color(edit: *const HexEdit) !u32 {
        const raw = edit.text();
        const digits = if (std.mem.startsWith(u8, raw, "#")) raw[1..] else raw;
        return switch (digits.len) {
            6 => 0xff000000 | @as(u32, try std.fmt.parseInt(u24, digits, 16)),
            8 => blk: {
                const rgba = try std.fmt.parseInt(u32, digits, 16);
                break :blk (rgba << 24) | (rgba >> 8);
            },
            else => error.InvalidHexColor,
        };
    }
};

test "a pasted RGB value replaces the selection and decodes as opaque" {
    var field: HexEdit = .{};
    field.insert("#a1b2c3");
    try std.testing.expectEqualStrings("#A1B2C3", field.text());
    try std.testing.expectEqual(@as(u32, 0xffa1b2c3), try field.color());
    field.select_all = true;
    field.insert("1a2b3c");
    try std.testing.expectEqual(@as(u32, 0xff1a2b3c), try field.color());
}

test "invalid or incomplete input never becomes an RGB color" {
    var field: HexEdit = .{};
    field.insert("invalid");
    try std.testing.expectEqualStrings("", field.text());
    field.insert("123");
    try std.testing.expectError(error.InvalidHexColor, field.color());
    field.insert("456");
    field.erase(2);
    try std.testing.expectEqualStrings("12456", field.text());
    try std.testing.expectError(error.InvalidHexColor, field.color());
}

test "RGBA hex preserves straight alpha and uses CSS channel order" {
    var field: HexEdit = .{};
    field.insert("#A1B2C380");
    try std.testing.expectEqual(@as(u32, 0x80a1b2c3), try field.color());
    field.select_all = true;
    field.insert("#ffffff00");
    try std.testing.expectEqual(@as(u32, 0x00ffffff), try field.color());
}
