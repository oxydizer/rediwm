const std = @import("std");
const tc = @import("model.zig").c;

fn feed(t: *tc.FT, bytes: []const u8) void {
    tc.ft_feed(t, bytes.ptr, bytes.len);
}

fn apc(t: *tc.FT, body: []const u8) void {
    feed(t, "\x1b_G");
    feed(t, body);
    feed(t, "\x1b\\");
}

fn take(t: *tc.FT, buf: []u8) []u8 {
    return buf[0..tc.ft_take_output(t, buf.ptr, buf.len)];
}

fn b64(dst: []u8, src: []const u8) []const u8 {
    return std.base64.standard.Encoder.encode(dst, src);
}

fn cellImage(t: *tc.FT, row: i32, col: i32, prev: *tc.FT_PlaceholderPrev) ?tc.FT_ImageCell {
    var next: tc.FT_PlaceholderPrev = std.mem.zeroes(tc.FT_PlaceholderPrev);
    var image: tc.FT_ImageCell = undefined;
    if (!tc.ft_image_cell(t, row, col, prev, &next, &image)) {
        prev.* = next;
        return null;
    }
    prev.* = next;
    return image;
}

const red_png = [_]u8{ 137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0, 0, 0, 31, 21, 196, 137, 0, 0, 0, 13, 73, 68, 65, 84, 120, 156, 99, 248, 207, 192, 240, 31, 0, 5, 0, 1, 255, 137, 153, 61, 29, 0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130 };
const huge_png = [_]u8{ 137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 1, 134, 160, 0, 1, 134, 160, 8, 2, 0, 0, 0, 39, 48, 156, 159, 0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130 };
const zlib_bomb = [_]u8{ 120, 156, 237, 193, 49, 1, 0, 0, 0, 194, 160, 245, 79, 109, 6, 127, 160, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 128, 215, 0, 13, 109, 0, 1 };

test "kitty graphics queries answer and do not keep the payload" {
    const t = tc.ft_new(4, 20) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    const query = "\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\";
    for (query) |byte| feed(t, &.{byte});
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b_Gi=31;OK\x1b\\", take(t, &buf));
    try std.testing.expectEqual(@as(usize, 0), tc.ft_graphics_bytes(t));

    apc(t, "a=q,i=31,e=T,U=1,C=1");
    const features = take(t, &buf);
    try std.testing.expect(std.mem.indexOf(u8, features, "e=T") != null);
    try std.testing.expect(std.mem.indexOf(u8, features, "U=1") != null);
    try std.testing.expect(std.mem.indexOf(u8, features, "C=1") != null);
    try std.testing.expect(std.mem.endsWith(u8, features, "OK\x1b\\"));
    apc(t, "a=q,i=9,e=f");
    try std.testing.expect(std.mem.indexOf(u8, take(t, &buf), "e=") == null);
}

test "a=p places an uploaded image again and keeps it while another placement remains" {
    const t = tc.ft_new(6, 8) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    tc.ft_cell_pixels(t, 1, 1);
    var encoded: [16]u8 = undefined;
    const payload = b64(&encoded, &[_]u8{ 255, 0, 0, 255 });
    var body: [64]u8 = undefined;
    apc(t, std.fmt.bufPrint(&body, "a=t,i=7,f=32,s=1,v=1;{s}", .{payload}) catch unreachable);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b_Gi=7;OK\x1b\\", take(t, &buf));
    const stored = tc.ft_graphics_bytes(t);
    try std.testing.expect(stored >= 4);

    apc(t, "a=p,i=7,p=1");
    try std.testing.expectEqualStrings("\x1b_Gi=7;OK\x1b\\", take(t, &buf));
    var row: c_int = undefined;
    var col: c_int = undefined;
    var shape: c_int = undefined;
    try std.testing.expect(tc.ft_cursor(t, &row, &col, &shape));
    try std.testing.expectEqual(@as(c_int, 1), row);
    try std.testing.expectEqual(@as(c_int, 1), col);

    apc(t, "a=p,i=7,p=2");
    _ = take(t, &buf);
    var prev = std.mem.zeroes(tc.FT_PlaceholderPrev);
    const first = cellImage(t, 0, 0, &prev) orelse return error.Missing;
    prev = std.mem.zeroes(tc.FT_PlaceholderPrev);
    const second = cellImage(t, 1, 1, &prev) orelse return error.Missing;
    try std.testing.expectEqual(@as(u32, 0xFFFF0000), first.pixels[0]);
    try std.testing.expectEqual(@as(u32, 0xFFFF0000), second.pixels[0]);

    apc(t, "a=d,d=i,i=7,p=1");
    _ = take(t, &buf);
    prev = std.mem.zeroes(tc.FT_PlaceholderPrev);
    try std.testing.expect(cellImage(t, 0, 0, &prev) == null);
    prev = std.mem.zeroes(tc.FT_PlaceholderPrev);
    try std.testing.expect(cellImage(t, 1, 1, &prev) != null);
    try std.testing.expectEqual(stored, tc.ft_graphics_bytes(t));

    apc(t, "a=p,i=7,p=3");
    try std.testing.expectEqualStrings("\x1b_Gi=7;OK\x1b\\", take(t, &buf));
    apc(t, "a=d,d=I,i=7,p=2");
    _ = take(t, &buf);
    try std.testing.expectEqual(stored, tc.ft_graphics_bytes(t));
    apc(t, "a=d,d=I,i=7");
    _ = take(t, &buf);
    try std.testing.expectEqual(@as(usize, 0), tc.ft_graphics_bytes(t));
    apc(t, "a=p,i=7");
    try std.testing.expectEqualStrings("\x1b_Gi=7;ENOENT\x1b\\", take(t, &buf));
}

test "placeholder cells inherit row and column from the cell to the left" {
    const t = tc.ft_new(4, 8) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    tc.ft_cell_pixels(t, 1, 1);
    var encoded: [16]u8 = undefined;
    const payload = b64(&encoded, &[_]u8{ 1, 0, 0, 0, 2, 0, 0, 0, 3 });
    var body: [80]u8 = undefined;
    apc(t, std.fmt.bufPrint(&body, "a=t,q=2,i=42,f=24,s=3,v=1;{s}", .{payload}) catch unreachable);
    apc(t, "a=p,q=2,U=1,i=42,c=3,r=1");
    feed(t, "\x1b[38;5;42m\xf4\x8e\xbb\xae\xcc\x85\xf4\x8e\xbb\xae\xf4\x8e\xbb\xae");
    var prev = std.mem.zeroes(tc.FT_PlaceholderPrev);
    const tiles = [_]i32{ 0, 1, 2 };
    for (tiles, 0..) |expect, column| {
        const image = cellImage(t, 0, @intCast(column), &prev) orelse return error.Missing;
        try std.testing.expectEqual(expect, image.tile_col);
        try std.testing.expectEqual(@as(c_int, 0), image.tile_row);
        const pixel = image.pixels[@intCast(column)];
        const channel: u32 = switch (column) {
            0 => (pixel >> 16) & 0xff,
            1 => (pixel >> 8) & 0xff,
            else => pixel & 0xff,
        };
        try std.testing.expectEqual(@as(u32, @intCast(column + 1)), channel);
    }
}

test "kitty crops clamp large extents and reject invalid origins" {
    const t = tc.ft_new(4, 8) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    apc(t, "a=t,q=2,i=42,f=24,s=2,v=2;AQIDBAUGBwgJCgsM");
    var buf: [64]u8 = undefined;
    apc(t, "a=p,i=42,x=1,y=1,w=4294967295,h=4294967295,C=1");
    try std.testing.expectEqualStrings("\x1b_Gi=42;OK\x1b\\", take(t, &buf));
    var prev = std.mem.zeroes(tc.FT_PlaceholderPrev);
    const image = cellImage(t, 0, 0, &prev) orelse return error.Missing;
    try std.testing.expectEqual(@as(c_int, 1), image.src_x);
    try std.testing.expectEqual(@as(c_int, 1), image.src_y);
    try std.testing.expectEqual(@as(c_int, 1), image.src_w);
    try std.testing.expectEqual(@as(c_int, 1), image.src_h);

    apc(t, "a=p,i=42,x=-2147483648,C=1");
    try std.testing.expectEqualStrings("\x1b_Gi=42;EINVAL\x1b\\", take(t, &buf));
    apc(t, "a=p,i=42,y=4294967296,C=1");
    try std.testing.expectEqualStrings("\x1b_Gi=42;EINVAL\x1b\\", take(t, &buf));
    apc(t, "a=p,i=42,x=2,C=1");
    try std.testing.expectEqualStrings("\x1b_Gi=42;EINVAL\x1b\\", take(t, &buf));
}

test "kitty zlib uploads span APCs and preserve RGBA and PNG pixels" {
    const terminal = tc.ft_new(4, 8) orelse return error.OutOfMemory;
    defer tc.ft_free(terminal);
    tc.ft_cell_pixels(terminal, 1, 1);
    var reply: [64]u8 = undefined;

    // zlib-compressed fb 1f b7 80, split in the middle of the DEFLATE block.
    apc(terminal, "a=T,i=7,f=32,o=z,s=1,v=1,C=1,m=1;eJz7Lb+9");
    try std.testing.expectEqual(0, take(terminal, &reply).len);
    apc(terminal, "m=0;AQAGOwJS");
    try std.testing.expectEqualStrings("\x1b_Gi=7;OK\x1b\\", take(terminal, &reply));
    var prev = std.mem.zeroes(tc.FT_PlaceholderPrev);
    const rgba = cellImage(terminal, 0, 0, &prev) orelse return error.Missing;
    try std.testing.expectEqual(0x807e105c, rgba.pixels[0]);
    try std.testing.expectEqual(4, tc.ft_graphics_bytes(terminal));

    // The outer zlib wrapper is independent of PNG's own compression.
    apc(terminal, "a=T,i=7,f=100,o=z,C=1;eJzrDPBz5+WS4mJgYOD19HAJAtKMIMzBBiTlRY90giVcHEMq5iT/OH/ggzwDKwPj/86ZtrJACQZPVz+XdU4JTQDMxBAe");
    try std.testing.expectEqualStrings("\x1b_Gi=7;OK\x1b\\", take(terminal, &reply));
    prev = std.mem.zeroes(tc.FT_PlaceholderPrev);
    const png = cellImage(terminal, 0, 0, &prev) orelse return error.Missing;
    try std.testing.expectEqual(0xffff0000, png.pixels[0]);
    try std.testing.expectEqual(4, tc.ft_graphics_bytes(terminal));
}

test "kitty zlib rejects damaged or incomplete streams and releases the transfer" {
    const terminal = tc.ft_new(4, 8) orelse return error.OutOfMemory;
    defer tc.ft_free(terminal);
    const rgb = [_]u8{ 0x78, 0x9c, 0x13, 0x54, 0x32, 0x06, 0, 0, 0xad, 0, 0x67 };
    const query = "a=q,i=5,f=24,s=1,v=1,o=z;";
    const invalid = "\x1b_Gi=5;EINVAL\x1b\\";
    var encoded: [32]u8 = undefined;
    var body: [96]u8 = undefined;
    var reply: [64]u8 = undefined;
    for (0..rgb.len) |length| {
        apc(terminal, try std.fmt.bufPrint(&body, query ++ "{s}", .{b64(&encoded, rgb[0..length])}));
        try std.testing.expectEqualStrings(invalid, take(terminal, &reply));
        try std.testing.expectEqual(0, tc.ft_graphics_bytes(terminal));
    }
    const flags = 1;
    const block = 2;
    const checksum = rgb.len - 1;
    for ([_]usize{ flags, block, checksum }) |at| {
        var corrupted = rgb;
        corrupted[at] ^= 1;
        apc(terminal, try std.fmt.bufPrint(&body, query ++ "{s}", .{b64(&encoded, &corrupted)}));
        try std.testing.expectEqualStrings(invalid, take(terminal, &reply));
        try std.testing.expectEqual(0, tc.ft_graphics_bytes(terminal));
    }
    apc(terminal, query ++ "eLsBAgM="); // Truncated dictionary ID.
    try std.testing.expectEqualStrings(invalid, take(terminal, &reply));
    apc(terminal, query ++ "eLsBAgME"); // Unsupported preset dictionary.
    try std.testing.expectEqualStrings("\x1b_Gi=5;ENOMEM\x1b\\", take(terminal, &reply));
    apc(terminal, try std.fmt.bufPrint(&body, query ++ "{s}", .{b64(&encoded, &rgb)}));
    try std.testing.expectEqualStrings("\x1b_Gi=5;OK\x1b\\", take(terminal, &reply));
    try std.testing.expectEqual(0, tc.ft_graphics_bytes(terminal));
}

test "kitty zlib growth shares the exact graphics budget with input and output pixels" {
    const terminal = tc.ft_new(4, 8) orelse return error.OutOfMemory;
    defer tc.ft_free(terminal);
    const transfer_capacity = 64;
    const samples = 800;
    const budget = transfer_capacity + samples * 3 + samples * 4;
    const query = "a=q,i=8,f=24,s=800,v=1,o=z;eJwTVDIWHEWjaBSNolE0ikbRKBpF1EMAugo+0A==";
    var reply: [64]u8 = undefined;
    tc.ft_graphics_set_budget(terminal, budget - 1);
    apc(terminal, query);
    try std.testing.expectEqualStrings("\x1b_Gi=8;ENOMEM\x1b\\", take(terminal, &reply));
    try std.testing.expectEqual(0, tc.ft_graphics_bytes(terminal));
    tc.ft_graphics_set_budget(terminal, budget);
    apc(terminal, query);
    try std.testing.expectEqualStrings("\x1b_Gi=8;OK\x1b\\", take(terminal, &reply));
    try std.testing.expectEqual(0, tc.ft_graphics_bytes(terminal));
}

test "oversized PNGs and decompression bombs are rejected without retained buffers" {
    const t = tc.ft_new(4, 8) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    tc.ft_graphics_set_budget(t, 1000);
    var encoded: [512]u8 = undefined;
    var body: [640]u8 = undefined;
    apc(t, std.fmt.bufPrint(&body, "a=T,f=100,q=0;{s}", .{b64(&encoded, &huge_png)}) catch unreachable);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b_Gi=0;EINVAL\x1b\\", take(t, &buf));
    try std.testing.expectEqual(@as(usize, 0), tc.ft_graphics_bytes(t));

    apc(t, std.fmt.bufPrint(&body, "a=T,f=24,s=10,v=10,o=z;{s}", .{b64(&encoded, &zlib_bomb)}) catch unreachable);
    try std.testing.expectEqualStrings("\x1b_Gi=0;ENOMEM\x1b\\", take(t, &buf));
    try std.testing.expectEqual(@as(usize, 0), tc.ft_graphics_bytes(t));

    apc(t, std.fmt.bufPrint(&body, "a=T,f=100;{s}", .{b64(&encoded, &red_png)}) catch unreachable);
    try std.testing.expectEqualStrings("\x1b_Gi=0;OK\x1b\\", take(t, &buf));
    var prev = std.mem.zeroes(tc.FT_PlaceholderPrev);
    const image = cellImage(t, 0, 0, &prev) orelse return error.Missing;
    try std.testing.expectEqual(@as(u32, 0xFFFF0000), image.pixels[0]);
}

test "incomplete transfers count toward the budget and a referenced image is not evicted" {
    const t = tc.ft_new(4, 8) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    tc.ft_cell_pixels(t, 1, 1);
    tc.ft_graphics_set_budget(t, 1000);
    var chunk: [800]u8 = undefined;
    @memset(&chunk, 1);
    var encoded: [1200]u8 = undefined;
    var body: [1400]u8 = undefined;
    apc(t, std.fmt.bufPrint(&body, "a=t,f=32,s=10,v=15,m=1;{s}", .{b64(&encoded, chunk[0..600])}) catch unreachable);
    const held = tc.ft_graphics_bytes(t);
    try std.testing.expect(held >= 600 and held <= 1000);
    apc(t, std.fmt.bufPrint(&body, "m=0;{s}", .{b64(&encoded, chunk[0..600])}) catch unreachable);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b_Gi=0;ENOMEM\x1b\\", take(t, &buf));
    try std.testing.expectEqual(@as(usize, 0), tc.ft_graphics_bytes(t));

    // Two stored images use 8 bytes. Twelve fits the next payload beside them,
    // but not that payload and the new pixels together, so the unreferenced
    // upload has to be dropped before the new image can be kept.
    tc.ft_graphics_set_budget(t, 16);
    const pixel = [_]u8{ 9, 0, 0, 255 };
    apc(t, std.fmt.bufPrint(&body, "a=T,i=1,f=32,s=1,v=1;{s}", .{b64(&encoded, &pixel)}) catch unreachable);
    try std.testing.expect(std.mem.endsWith(u8, take(t, &buf), "OK\x1b\\"));
    apc(t, std.fmt.bufPrint(&body, "a=t,i=2,f=32,s=1,v=1;{s}", .{b64(&encoded, &[_]u8{ 0, 9, 0, 255 })}) catch unreachable);
    _ = take(t, &buf);
    apc(t, std.fmt.bufPrint(&body, "a=t,i=3,f=32,s=1,v=1;{s}", .{b64(&encoded, &[_]u8{ 0, 0, 9, 255 })}) catch unreachable);
    try std.testing.expect(std.mem.endsWith(u8, take(t, &buf), "OK\x1b\\"));
    var prev = std.mem.zeroes(tc.FT_PlaceholderPrev);
    const kept = cellImage(t, 0, 0, &prev) orelse return error.Missing;
    try std.testing.expectEqual(@as(u32, 9), (kept.pixels[0] >> 16) & 0xff);
    apc(t, "a=p,i=2");
    try std.testing.expectEqualStrings("\x1b_Gi=2;ENOENT\x1b\\", take(t, &buf));
}

test "a full budget of placed images refuses a new upload" {
    const t = tc.ft_new(4, 8) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    tc.ft_cell_pixels(t, 1, 1);
    tc.ft_graphics_set_budget(t, 16);
    var encoded: [16]u8 = undefined;
    var body: [64]u8 = undefined;
    apc(t, std.fmt.bufPrint(&body, "a=T,i=1,f=32,s=1,v=1;{s}", .{b64(&encoded, &[_]u8{ 9, 0, 0, 255 })}) catch unreachable);
    apc(t, std.fmt.bufPrint(&body, "a=T,i=2,f=32,s=1,v=1;{s}", .{b64(&encoded, &[_]u8{ 0, 9, 0, 255 })}) catch unreachable);
    var buf: [64]u8 = undefined;
    _ = take(t, &buf);
    apc(t, std.fmt.bufPrint(&body, "a=t,i=3,f=32,s=1,v=1;{s}", .{b64(&encoded, &[_]u8{ 0, 0, 9, 255 })}) catch unreachable);
    try std.testing.expectEqualStrings("\x1b_Gi=3;ENOMEM\x1b\\", take(t, &buf));
    var prev = std.mem.zeroes(tc.FT_PlaceholderPrev);
    const first = cellImage(t, 0, 0, &prev) orelse return error.Missing;
    prev = std.mem.zeroes(tc.FT_PlaceholderPrev);
    const second = cellImage(t, 1, 1, &prev) orelse return error.Missing;
    try std.testing.expectEqual(@as(u32, 9), (first.pixels[0] >> 16) & 0xff);
    try std.testing.expectEqual(@as(u32, 9), (second.pixels[0] >> 8) & 0xff);
}
