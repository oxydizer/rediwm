const std = @import("std");
const testing = std.testing;
const xcursor = @import("xcursor.zig");

// Extended file and first image headers, and interleaved sizes with
// differing frame dimensions. Xcursor words are always little-endian.
const image_type = 0xfffd0002;
const first_image = 56;
const small_image = 104;
const last_image = 144;
const last_offset_word = 13;
const first_delay_word = first_image / 4 + 8;
const small_pixel_word = small_image / 4 + 9;
const fixture = [_]u32{ 0x72756358, 20, 0x10000, 3, 0 } ++
    [_]u32{ image_type, 32, first_image } ++
    [_]u32{ image_type, 16, small_image } ++
    [_]u32{ image_type, 32, last_image } ++
    [_]u32{ 40, image_type, 32, 1, 2, 1, 1, 0, 41, 0, 0x80402010, 0xff00ff00 } ++
    [_]u32{ 36, image_type, 16, 1, 1, 1, 0, 0, 0, 0xff224466 } ++
    [_]u32{ 36, image_type, 32, 1, 1, 1, 0, 0, 42, 0xff0000ff };

fn writeCursor(tmp: *const testing.TmpDir, path: []const u8, words: []const u32) !void {
    var bytes: [@sizeOf(@TypeOf(fixture))]u8 = undefined;
    for (words, 0..) |word, i| std.mem.writeInt(u32, bytes[i * 4 ..][0..4], word, .little);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = bytes[0 .. words.len * 4] });
}

test "Xcursor selects by nominal size, keeps frame order and uses absolute animation time" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeCursor(&tmp, "test", &fixture);
    const path = try tmp.dir.realPathFileAlloc(testing.io, "test", a);
    defer a.free(path);

    // An equal distance picks the first nominal size. Only the chosen
    // frames need to fit the pixel budget.
    const animated = try xcursor.load(a, path.ptr, 24, 12);
    defer animated.deinit(a);
    try testing.expectEqual(32, animated.nominal);
    try testing.expectEqual(2, animated.frames.len);
    try testing.expectEqual(1, animated.frames[0].hotspot_x);
    try testing.expectEqualSlices(u32, &.{ 0x80402010, 0xff00ff00 }, animated.frames[0].pixels);
    try testing.expectEqual(0xff0000ff, animated.frames[1].pixels[0]);
    try testing.expectEqual(83, animated.cycle_ms);
    try testing.expectEqual(xcursor.Cursor.Phase{ .index = 0, .remaining_ms = 1 }, animated.phase(40));
    try testing.expectEqual(xcursor.Cursor.Phase{ .index = 1, .remaining_ms = 42 }, animated.phase(41));
    try testing.expectEqual(xcursor.Cursor.Phase{ .index = 0, .remaining_ms = 41 }, animated.phase(83 * 1000));
    try testing.expectError(error.PixelLimit, xcursor.load(a, path.ptr, 32, 11));

    const single = try xcursor.load(a, path.ptr, 20, 4);
    defer single.deinit(a);
    try testing.expectEqual(16, single.nominal);
    try testing.expectEqual(0, single.frames[0].delay_ms);
    try testing.expect(single.phase(100).remaining_ms == null);
}

test "Xcursor limits repeated offsets, handles zero and large delays, and checks unselected frames" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var repeated = fixture;
    repeated[last_offset_word] = first_image; // Last image shares the first one's payload.
    repeated[first_delay_word] = 0;
    try writeCursor(&tmp, "test", &repeated);
    const path = try tmp.dir.realPathFileAlloc(testing.io, "test", a);
    defer a.free(path);
    try testing.expectError(error.PixelLimit, xcursor.load(a, path.ptr, 32, 12));
    const zero = try xcursor.load(a, path.ptr, 32, 16);
    defer zero.deinit(a);
    try testing.expect(zero.phase(0).remaining_ms.? > 0);

    repeated[first_delay_word] = std.math.maxInt(u32);
    try writeCursor(&tmp, "test", &repeated);
    const slow = try xcursor.load(a, path.ptr, 32, 16);
    defer slow.deinit(a);
    try testing.expectEqual(2 * @as(i64, std.math.maxInt(u32)), slow.cycle_ms);
    try testing.expectEqual(1, slow.phase(std.math.maxInt(u32)).index);

    try writeCursor(&tmp, "test", fixture[0 .. fixture.len - 1]);
    try testing.expectError(error.InvalidImage, xcursor.load(a, path.ptr, 16, 4));
}

test "Xcursor search honors path precedence, inherited aliases, and the shared pixel budget" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(home);
    try tmp.dir.createDirPath(io, "first/child/cursors");
    try tmp.dir.createDirPath(io, "second/child/cursors");
    try tmp.dir.createDirPath(io, "first/parent/cursors");
    try tmp.dir.createDirPath(io, "first/default/cursors");
    try tmp.dir.writeFile(io, .{ .sub_path = "first/child/index.theme", .data = "[Icon Theme]\nInherits = child, ../bad, parent\n" });
    try writeCursor(&tmp, "first/child/cursors/xterm", &fixture);
    var other = fixture;
    other[small_pixel_word] = 0xff000000;
    try writeCursor(&tmp, "second/child/cursors/text", &other);
    try writeCursor(&tmp, "first/parent/cursors/hand2", &other);
    try writeCursor(&tmp, "first/default/cursors/left_ptr", &fixture);

    var theme = try xcursor.Theme.init(a, .{ .home = home, .path = "~/first:~/second", .name = "child", .size = 16 });
    defer theme.deinit();
    theme.pixel_budget = 12;
    try testing.expect(theme.get("../xterm") == null);
    try testing.expectEqual(0xff224466, theme.get("text").?.frames[0].pixels[0]);
    try testing.expectEqual(0xff000000, theme.get("pointer").?.frames[0].pixels[0]);
    try testing.expectEqual(0xff224466, theme.get("default").?.frames[0].pixels[0]);
    try testing.expectEqual(0, theme.pixel_budget);
    try testing.expect(theme.get("left_ptr") == null);
    try testing.expect(theme.get("default") != null);
}
