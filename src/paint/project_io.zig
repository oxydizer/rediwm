//! Versioned Paint project storage, independent of the window system.
//! A project preserves editable layers and their exact premultiplied pixels.
//! PNG is a separate flattened export. Neither the history nor the view state
//! forms part of the file, so opening a project starts a new edit session.
//!
//! All multi-byte fields are little-endian. Version 1 consists of:
//!   8-byte signature; u32 width, height and layer count; u64 active layer ID;
//!   one record per layer in bottom-to-top order:
//!     u64 ID, u16 UTF-8 name byte count, u8 flags (visible, locked), u8 opacity,
//!     u8 blend mode, 3 reserved zero bytes, name bytes, width*height u32 pixels;
//!   u32 CRC32 over all preceding bytes.
const std = @import("std");
const model = @import("model.zig");

pub const signature = "RDPNT1\r\n";
const header_size = signature.len + 4 + 4 + 4 + 8;
const layer_header_size = 16;
const checksum_size = 4;
const max_name_bytes = 64;

/// Callers should reject larger files before allocating a read buffer.
pub const max_encoded_bytes = model.max_document_bytes + header_size +
    model.max_layers * (layer_header_size + max_name_bytes) + checksum_size;

fn encodeBlend(mode: model.BlendMode) u8 {
    return switch (mode) {
        .normal => 0,
        .multiply => 1,
        .screen => 2,
        .overlay => 3,
        .darken => 4,
        .lighten => 5,
    };
}

fn decodeBlend(value: u8) !model.BlendMode {
    return switch (value) {
        0 => .normal,
        1 => .multiply,
        2 => .screen,
        3 => .overlay,
        4 => .darken,
        5 => .lighten,
        else => error.InvalidProject,
    };
}

fn writeInt(comptime T: type, bytes: []u8, cursor: *usize, value: T) void {
    const size = @sizeOf(T);
    std.mem.writeInt(T, bytes[cursor.*..][0..size], value, .little);
    cursor.* += size;
}

fn readInt(comptime T: type, bytes: []const u8, cursor: *usize) !T {
    const size = @sizeOf(T);
    if (cursor.* > bytes.len or size > bytes.len - cursor.*)
        return error.InvalidProject;
    defer cursor.* += size;
    return std.mem.readInt(T, bytes[cursor.*..][0..size], .little);
}

fn validName(name: []const u8) bool {
    return name.len > 0 and name.len <= max_name_bytes and
        std.unicode.utf8ValidateSlice(name) and std.mem.indexOfScalar(u8, name, 0) == null;
}

fn validPixel(pixel: u32) bool {
    const alpha = pixel >> 24;
    return (pixel >> 16) & 255 <= alpha and
        (pixel >> 8) & 255 <= alpha and pixel & 255 <= alpha;
}

/// Write a snapshot of the current layer stack. The caller owns the bytes.
pub fn encode(allocator: std.mem.Allocator, canvas: *const model.Canvas) ![]u8 {
    const count = try model.pixelCount(canvas.width, canvas.height);
    const layers = canvas.layers.items;
    if (layers.len == 0 or layers.len > model.max_layers or
        count > model.max_document_bytes / @sizeOf(u32) / layers.len)
        return error.InvalidProject;

    var size = header_size + checksum_size;
    for (layers) |layer| {
        if (!validName(layer.label()) or layer.pixels.len != count)
            return error.InvalidProject;
        size += layer_header_size + layer.label().len + count * @sizeOf(u32);
    }
    const bytes = try allocator.alloc(u8, size);
    errdefer allocator.free(bytes);
    @memcpy(bytes[0..signature.len], signature);
    var cursor: usize = signature.len;
    writeInt(u32, bytes, &cursor, canvas.width);
    writeInt(u32, bytes, &cursor, canvas.height);
    writeInt(u32, bytes, &cursor, @intCast(layers.len));
    writeInt(u64, bytes, &cursor, canvas.active_layer_id);

    for (layers) |layer| {
        writeInt(u64, bytes, &cursor, layer.id);
        writeInt(u16, bytes, &cursor, @intCast(layer.label().len));
        bytes[cursor] = @as(u8, @intFromBool(layer.visible)) |
            (@as(u8, @intFromBool(layer.locked)) << 1);
        bytes[cursor + 1] = layer.opacity;
        bytes[cursor + 2] = encodeBlend(layer.blend_mode);
        @memset(bytes[cursor + 3 ..][0..3], 0);
        cursor += 6;
        @memcpy(bytes[cursor..][0..layer.label().len], layer.label());
        cursor += layer.label().len;
        for (layer.pixels) |pixel| {
            if (!validPixel(pixel)) return error.InvalidProject;
            writeInt(u32, bytes, &cursor, pixel);
        }
    }
    writeInt(u32, bytes, &cursor, std.hash.Crc32.hash(bytes[0..cursor]));
    std.debug.assert(cursor == size);
    return bytes;
}

/// Reconstruct a layered canvas. Validate the complete payload before the
/// model allocates owned layers; reject unknown versions or trailing data.
/// The returned canvas owns its layer buffers and can be edited independently
/// of the input bytes. Neither malformed input nor an allocation failure can
/// change an existing document.
pub fn decode(allocator: std.mem.Allocator, input: []const u8) !model.Canvas {
    if (input.len < header_size + checksum_size or input.len > max_encoded_bytes or
        !std.mem.eql(u8, input[0..signature.len], signature))
        return error.InvalidProject;
    const payload = input[0 .. input.len - checksum_size];
    if (std.hash.Crc32.hash(payload) != std.mem.readInt(u32, input[payload.len..][0..4], .little))
        return error.InvalidProject;

    var cursor: usize = signature.len;
    const width = try readInt(u32, payload, &cursor);
    const height = try readInt(u32, payload, &cursor);
    const layer_count = try readInt(u32, payload, &cursor);
    const active_id = try readInt(u64, payload, &cursor);
    const pixel_count = model.pixelCount(width, height) catch return error.InvalidProject;
    if (layer_count == 0 or layer_count > model.max_layers or
        pixel_count > model.max_document_bytes / @sizeOf(u32) / layer_count)
        return error.InvalidProject;
    const all_pixels = pixel_count * @as(usize, layer_count);
    const pixels_per_layer = pixel_count * @sizeOf(u32);
    const minimum_layer_size = layer_header_size + pixels_per_layer + 1;
    if (minimum_layer_size * layer_count > payload.len - cursor)
        return error.InvalidProject;

    // Keep temporary pixels contiguous and free them after initFromLayers
    // copies validated layer data into its own storage.
    const pixels = try allocator.alloc(u32, all_pixels);
    defer allocator.free(pixels);
    var layers: [model.max_layers]model.Layer = undefined;
    for (layers[0..layer_count], 0..) |*layer, layer_index| {
        const id = try readInt(u64, payload, &cursor);
        const name_len = try readInt(u16, payload, &cursor);
        if (id == 0 or id == std.math.maxInt(u64) or payload.len - cursor < 6)
            return error.InvalidProject;
        for (layers[0..layer_index]) |previous| {
            if (previous.id == id) return error.InvalidProject;
        }
        const flags = payload[cursor];
        const opacity = payload[cursor + 1];
        const blend = try decodeBlend(payload[cursor + 2]);
        if (flags & ~@as(u8, 3) != 0 or
            !std.mem.eql(u8, payload[cursor + 3 ..][0..3], &.{ 0, 0, 0 }))
            return error.InvalidProject;
        cursor += 6;
        if (name_len > payload.len - cursor) return error.InvalidProject;
        const name = payload[cursor..][0..name_len];
        if (!validName(name)) return error.InvalidProject;
        cursor += name_len;
        if (pixels_per_layer > payload.len - cursor)
            return error.InvalidProject;
        const layer_pixels = pixels[layer_index * pixel_count ..][0..pixel_count];
        for (layer_pixels) |*pixel| {
            pixel.* = try readInt(u32, payload, &cursor);
            if (!validPixel(pixel.*)) return error.InvalidProject;
        }
        layer.* = .{
            .id = id,
            .name = model.Label.init(name) catch return error.InvalidProject,
            .visible = flags & 1 != 0,
            .locked = flags & 2 != 0,
            .opacity = opacity,
            .blend_mode = blend,
            .pixels = layer_pixels,
        };
    }
    if (cursor != payload.len) return error.InvalidProject;
    const found_active = for (layers[0..layer_count]) |layer| {
        if (layer.id == active_id) break true;
    } else false;
    if (!found_active) return error.InvalidProject;
    return model.Canvas.initFromLayers(allocator, width, height, layers[0..layer_count], active_id);
}

fn refreshChecksum(bytes: []u8) void {
    const payload = bytes[0 .. bytes.len - checksum_size];
    std.mem.writeInt(u32, bytes[payload.len..][0..4], std.hash.Crc32.hash(payload), .little);
}

test "project roundtrip preserves layer metadata and exact premultiplied pixels" {
    const t = std.testing;
    var backdrop = [_]u32{ 0xffabcdef, 0xff0000ff, 0xff112233, 0xff000000 };
    var ink = [_]u32{ 0x00000000, 0x80401008, 0xff00ccff, 0x01000001 };
    var shadow = [_]u32{ 0x01010101, 0x00000000, 0x80800000, 0x40004000 };
    const layers = [_]model.Layer{
        .{
            .id = 1,
            .name = try model.Label.init("Background"),
            .visible = true,
            .locked = true,
            .opacity = 255,
            .blend_mode = .normal,
            .pixels = &backdrop,
        },
        .{
            .id = 17,
            .name = try model.Label.init("Ink"),
            .visible = true,
            .locked = false,
            .opacity = 173,
            .blend_mode = .multiply,
            .pixels = &ink,
        },
        .{
            .id = 9,
            .name = try model.Label.init("Shadows"),
            .visible = false,
            .locked = false,
            .opacity = 128,
            .blend_mode = .screen,
            .pixels = &shadow,
        },
    };
    var canvas = try model.Canvas.initFromLayers(t.allocator, 2, 2, &layers, 17);
    defer canvas.deinit();
    const bytes = try encode(t.allocator, &canvas);
    defer t.allocator.free(bytes);
    var opened = try decode(t.allocator, bytes);
    defer opened.deinit();
    try t.expectEqual(@as(u32, 2), opened.width);
    try t.expectEqual(@as(u32, 2), opened.height);
    try t.expectEqual(@as(u64, 17), opened.active_layer_id);
    try t.expect(!opened.canUndo());
    try t.expect(!opened.canRedo());
    try t.expectEqual(layers.len, opened.layers.items.len);
    for (layers, opened.layers.items) |expected, got| {
        try t.expectEqual(expected.id, got.id);
        try t.expectEqualStrings(expected.label(), got.label());
        try t.expectEqual(expected.visible, got.visible);
        try t.expectEqual(expected.locked, got.locked);
        try t.expectEqual(expected.opacity, got.opacity);
        try t.expectEqual(expected.blend_mode, got.blend_mode);
        try t.expectEqualSlices(u32, expected.pixels, got.pixels);
    }
    try t.expectEqualSlices(u32, canvas.pixels, opened.pixels);
    const again = try encode(t.allocator, &opened);
    defer t.allocator.free(again);
    try t.expectEqualSlices(u8, bytes, again);
}

test "project fails cleanly on malformed bounds, identity, format and pixels" {
    const t = std.testing;
    var canvas = try model.Canvas.init(t.allocator, 2, 2);
    defer canvas.deinit();
    const bytes = try encode(t.allocator, &canvas);
    defer t.allocator.free(bytes);
    const original = try t.allocator.dupe(u8, bytes);
    defer t.allocator.free(original);

    // A missing byte or a corrupt payload does not reach the model.
    for (0..bytes.len) |len| try t.expectError(error.InvalidProject, decode(t.allocator, bytes[0..len]));
    bytes[signature.len] ^= 1;
    try t.expectError(error.InvalidProject, decode(t.allocator, bytes));
    @memcpy(bytes, original);

    // Valid CRC is not sufficient: reject semantic violations as well.
    bytes[0] = 'x';
    refreshChecksum(bytes);
    try t.expectError(error.InvalidProject, decode(t.allocator, bytes));
    @memcpy(bytes, original);
    std.mem.writeInt(u32, bytes[signature.len..][0..4], 0, .little);
    refreshChecksum(bytes);
    try t.expectError(error.InvalidProject, decode(t.allocator, bytes));
    @memcpy(bytes, original);
    std.mem.writeInt(u64, bytes[signature.len + 12 ..][0..8], 0, .little);
    refreshChecksum(bytes);
    try t.expectError(error.InvalidProject, decode(t.allocator, bytes));
    @memcpy(bytes, original);
    bytes[header_size + 10] = 0x80; // Reserved flag.
    refreshChecksum(bytes);
    try t.expectError(error.InvalidProject, decode(t.allocator, bytes));
    @memcpy(bytes, original);
    bytes[header_size + 12] = 0xff; // Unknown blend mode.
    refreshChecksum(bytes);
    try t.expectError(error.InvalidProject, decode(t.allocator, bytes));
    @memcpy(bytes, original);
    bytes[header_size + 13] = 1; // Reserved byte.
    refreshChecksum(bytes);
    try t.expectError(error.InvalidProject, decode(t.allocator, bytes));
    @memcpy(bytes, original);
    const name_len = std.mem.readInt(u16, bytes[header_size + 8 ..][0..2], .little);
    const first_pixel = header_size + layer_header_size + name_len;
    const second_layer = first_pixel + 2 * 2 * @sizeOf(u32);
    std.mem.copyForwards(u8, bytes[second_layer..][0..8], bytes[header_size..][0..8]);
    refreshChecksum(bytes);
    try t.expectError(error.InvalidProject, decode(t.allocator, bytes));
    @memcpy(bytes, original);
    const trailing = try t.allocator.alloc(u8, bytes.len + 1);
    defer t.allocator.free(trailing);
    @memcpy(trailing[0 .. bytes.len - checksum_size], bytes[0 .. bytes.len - checksum_size]);
    trailing[bytes.len - checksum_size] = 0;
    refreshChecksum(trailing);
    try t.expectError(error.InvalidProject, decode(t.allocator, trailing));
    std.mem.writeInt(u32, bytes[first_pixel..][0..4], 0x00123456, .little);
    refreshChecksum(bytes);
    try t.expectError(error.InvalidProject, decode(t.allocator, bytes));
}

test "project allocation failure does not leak or modify an existing document" {
    const t = std.testing;
    var canvas = try model.Canvas.init(t.allocator, 4, 3);
    defer canvas.deinit();
    const input = try encode(t.allocator, &canvas);
    defer t.allocator.free(input);
    try t.checkAllAllocationFailures(t.allocator, struct {
        fn roundtrip(allocator: std.mem.Allocator, source: *const model.Canvas, bytes: []const u8) !void {
            const encoded = try encode(allocator, source);
            defer allocator.free(encoded);
            try t.expectEqualSlices(u8, bytes, encoded);
            var decoded = try decode(allocator, encoded);
            defer decoded.deinit();
            try t.expectEqualSlices(u32, source.pixels, decoded.pixels);
        }
    }.roundtrip, .{ &canvas, input });
    try t.expectEqual(@as(u32, 4), canvas.width);
    try t.expectEqual(@as(u32, 3), canvas.height);
}
