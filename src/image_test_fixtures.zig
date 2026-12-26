//! Test-only deterministic image fixtures, shared by Images and Files regressions.
const std = @import("std");

fn testChunk(writer: *std.Io.Writer, kind: [4]u8, payload: []const u8) !void {
    try writer.writeInt(u32, @intCast(payload.len), .big);
    try writer.writeAll(&kind);
    try writer.writeAll(payload);
    var crc = std.hash.Crc32.init();
    crc.update(&kind);
    crc.update(payload);
    try writer.writeInt(u32, crc.final(), .big);
}

/// Deterministic, highly compressible 8640×4320 RGB fixture without allocating
/// a full uncompressed source image in the test generator.
pub fn largePngFixture() ![]u8 {
    const allocator = std.testing.allocator;
    var compressed = try std.Io.Writer.Allocating.initCapacity(allocator, 4096);
    defer compressed.deinit();
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var deflate = try std.compress.flate.Compress.init(&compressed.writer, &window, .zlib, .fastest);
    var row: [1 + 8640 * 3]u8 = undefined;
    row[0] = 0;
    for (0..8640) |x| {
        row[1 + x * 3 ..][0..3].* = if (x < 4320) .{ 18, 92, 201 } else .{ 211, 87, 33 };
    }
    for (0..4320) |_| try deflate.writer.writeAll(&row);
    try deflate.finish();

    var output = std.Io.Writer.Allocating.init(allocator);
    errdefer output.deinit();
    try output.writer.writeAll("\x89PNG\r\n\x1a\n");
    var header: [13]u8 = @splat(0);
    std.mem.writeInt(u32, header[0..4], 8640, .big);
    std.mem.writeInt(u32, header[4..8], 4320, .big);
    header[8] = 8;
    header[9] = 2;
    try testChunk(&output.writer, "IHDR".*, &header);
    try testChunk(&output.writer, "IDAT".*, compressed.written());
    try testChunk(&output.writer, "IEND".*, "");
    return output.toOwnedSlice();
}
