//! Who made a display, from its EDID, in the words that wlroots uses: kanshi
//! and others recognize displays by make, model and serial number.
const std = @import("std");

pub const Name = struct {
    /// Three letters; `vendor` has the full name.
    pnp: [3]u8,
    model: [16]u8 = @splat(0),
    serial: [16]u8 = @splat(0),
};

const magic = "\x00\xff\xff\xff\xff\xff\xff\x00";
const serial_tag = 0xff;
const name_tag = 0xfc;

pub fn parse(edid: []const u8) ?Name {
    if (edid.len < 128 or !std.mem.startsWith(u8, edid, magic)) return null;
    const letters = std.mem.readInt(u16, edid[8..10], .big);
    var name: Name = .{ .pnp = .{ letter(letters >> 10), letter(letters >> 5), letter(letters) } };
    text(edid, name_tag, &name.model);
    if (name.model[0] == 0) _ = std.fmt.bufPrint(&name.model, "0x{X:0>4}", .{std.mem.readInt(u16, edid[10..12], .little)}) catch unreachable;
    text(edid, serial_tag, &name.serial);
    const number = std.mem.readInt(u32, edid[12..16], .little);
    if (name.serial[0] == 0 and number != 0) _ = std.fmt.bufPrint(&name.serial, "0x{X:0>8}", .{number}) catch unreachable;
    return name;
}

fn letter(bits: u16) u8 {
    return '@' + @as(u8, @intCast(bits & 0x1f));
}

/// The first display descriptor of this kind, up to its line feed.
fn text(edid: []const u8, tag: u8, out: *[16]u8) void {
    for ([_]usize{ 54, 72, 90, 108 }) |start| {
        const block = edid[start..][0..18];
        if (block[0] != 0 or block[1] != 0 or block[2] != 0 or block[3] != tag) continue;
        const content = std.mem.trimEnd(u8, std.mem.sliceTo(std.mem.sliceTo(block[5..18], '\n'), 0), " ");
        for (content, out[0..content.len]) |byte, *to| to.* = if (std.ascii.isPrint(byte)) byte else '?';
        return;
    }
}

/// The company behind the three letters, from hwdata's `pnp.ids`.
pub fn vendor(list: []const u8, pnp: [3]u8) ?[]const u8 {
    var lines = std.mem.tokenizeScalar(u8, list, '\n');
    while (lines.next()) |line| {
        if (line.len > 4 and line[3] == '\t' and std.mem.eql(u8, line[0..3], &pnp)) return line[4..];
    }
    return null;
}

test "display names follow wlroots, with and without descriptors" {
    const t = std.testing;
    var edid: [128]u8 = @splat(0);
    @memcpy(edid[0..8], magic);
    std.mem.writeInt(u16, edid[8..10], (4 << 10) | (5 << 5) | 12, .big); // DEL
    std.mem.writeInt(u16, edid[10..12], 0xa0b1, .little);
    const plain = parse(&edid).?;
    try t.expectEqualStrings("DEL", &plain.pnp);
    try t.expectEqualStrings("0xA0B1", std.mem.sliceTo(&plain.model, 0));
    try t.expectEqualStrings("", std.mem.sliceTo(&plain.serial, 0));
    std.mem.writeInt(u32, edid[12..16], 0x1234, .little);
    try t.expectEqualStrings("0x00001234", std.mem.sliceTo(&parse(&edid).?.serial, 0));
    @memcpy(edid[72..90], "\x00\x00\x00\xfc\x00DELL U2720Q\n ");
    @memcpy(edid[90..108], "\x00\x00\x00\xff\x00ABCDEFGHIJKLM");
    const full = parse(&edid).?;
    try t.expectEqualStrings("DELL U2720Q", std.mem.sliceTo(&full.model, 0));
    try t.expectEqualStrings("ABCDEFGHIJKLM", std.mem.sliceTo(&full.serial, 0));
    edid[0] = 1;
    try t.expect(parse(&edid) == null and parse(edid[0..100]) == null);
    try t.expectEqualStrings("Dell Inc.", vendor("DCO\tA\nDEL\tDell Inc.\n", "DEL".*).?);
    try t.expect(vendor("DEL\tDell Inc.", "XYZ".*) == null);
}
