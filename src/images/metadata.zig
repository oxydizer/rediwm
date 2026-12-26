//! What a JPEG, PNG or WebP says about its pixels besides the pixels: the EXIF
//! orientation and the embedded ICC profile. Bounded parsing only; anything
//! malformed counts as absent, so a damaged tag never loses the picture.
const std = @import("std");

pub const Metadata = struct {
    /// EXIF orientation 1..8; 1 is upright.
    orientation: u8 = 1,
    /// ICC profile, allocated by the caller's allocator.
    icc: ?[]u8 = null,

    pub fn deinit(self: Metadata, a: std.mem.Allocator) void {
        if (self.icc) |profile| a.free(profile);
    }
};

/// Real profiles are a few hundred bytes to about 2 MiB (printer tables).
const max_icc_bytes = 4 << 20;
const png_signature = "\x89PNG\r\n\x1a\n";
const exif_prefix = "Exif\x00\x00";
const icc_prefix = "ICC_PROFILE\x00";

pub fn isJpeg(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, "\xff\xd8\xff");
}

pub fn isPng(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, png_signature);
}

pub fn isWebp(bytes: []const u8) bool {
    return bytes.len >= 12 and std.mem.startsWith(u8, bytes, "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP");
}

pub fn read(a: std.mem.Allocator, bytes: []const u8) Metadata {
    if (isJpeg(bytes)) return readJpeg(a, bytes);
    if (isPng(bytes)) return readPng(a, bytes);
    if (isWebp(bytes)) return readWebp(a, bytes);
    return .{};
}

fn readJpeg(a: std.mem.Allocator, bytes: []const u8) Metadata {
    var result: Metadata = .{};
    // A profile over 64 KiB is cut into numbered segments, in any order.
    var parts: [256][]const u8 = @splat("");
    var part_count: usize = 0;
    var have_exif = false;
    var at: usize = 2;
    while (at + 4 <= bytes.len and bytes[at] == 0xff) {
        const marker = bytes[at + 1];
        if (marker == 0xff) { // Fill byte.
            at += 1;
            continue;
        }
        if (marker == 0x01 or (marker >= 0xd0 and marker <= 0xd8)) { // No length.
            at += 2;
            continue;
        }
        // Start of scan or end of image: no more metadata that counts.
        if (marker == 0xda or marker == 0xd9) break;
        const length: usize = std.mem.readInt(u16, bytes[at + 2 ..][0..2], .big);
        if (length < 2 or length > bytes.len - at - 2) break;
        const body = bytes[at + 4 .. at + 2 + length];
        if (marker == 0xe1 and !have_exif and std.mem.startsWith(u8, body, exif_prefix)) {
            result.orientation = orientationTag(body[exif_prefix.len..]);
            have_exif = true;
        } else if (marker == 0xe2 and body.len > icc_prefix.len + 2 and std.mem.startsWith(u8, body, icc_prefix)) {
            const number = body[icc_prefix.len];
            const total = body[icc_prefix.len + 1];
            if (number >= 1 and number <= total) {
                parts[number - 1] = body[icc_prefix.len + 2 ..];
                part_count = total;
            }
        }
        at += 2 + length;
    }
    for (parts[0..part_count]) |part| {
        if (part.len == 0) return result; // A missing piece: no usable profile.
    }
    if (part_count > 0) result.icc = std.mem.concat(a, u8, parts[0..part_count]) catch null;
    return result;
}

fn readPng(a: std.mem.Allocator, bytes: []const u8) Metadata {
    var result: Metadata = .{};
    var at: usize = png_signature.len;
    while (bytes.len - at >= 12) {
        const length: usize = std.mem.readInt(u32, bytes[at..][0..4], .big);
        if (length > bytes.len - at - 12) break;
        const kind = bytes[at + 4 ..][0..4];
        const body = bytes[at + 8 ..][0..length];
        if (std.mem.eql(u8, kind, "eXIf")) {
            result.orientation = orientationTag(body);
        } else if (std.mem.eql(u8, kind, "iCCP") and result.icc == null) {
            result.icc = inflateProfile(a, body);
        } else if (std.mem.eql(u8, kind, "IEND")) break;
        at += length + 12;
    }
    return result;
}

fn readWebp(a: std.mem.Allocator, bytes: []const u8) Metadata {
    var result: Metadata = .{};
    var at: usize = 12;
    while (at + 8 <= bytes.len) {
        const length: usize = std.mem.readInt(u32, bytes[at + 4 ..][0..4], .little);
        if (length > bytes.len - at - 8) break;
        const kind = bytes[at..][0..4];
        const body = bytes[at + 8 ..][0..length];
        if (std.mem.eql(u8, kind, "EXIF")) {
            // The prefix belongs to JPEG, but some writers keep it.
            result.orientation = orientationTag(if (std.mem.startsWith(u8, body, exif_prefix)) body[exif_prefix.len..] else body);
        } else if (std.mem.eql(u8, kind, "ICCP") and result.icc == null and length <= max_icc_bytes) {
            result.icc = a.dupe(u8, body) catch null;
        }
        at += 8 + length + (length & 1);
    }
    return result;
}

/// `name NUL method zlib-stream`; method 0 is the only one there is.
fn inflateProfile(a: std.mem.Allocator, body: []const u8) ?[]u8 {
    const name_end = std.mem.indexOfScalar(u8, body, 0) orelse return null;
    if (body.len < name_end + 3 or body[name_end + 1] != 0) return null;
    var input: std.Io.Reader = .fixed(body[name_end + 2 ..]);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var inflate: std.compress.flate.Decompress = .init(&input, .zlib, &window);
    return inflate.reader.allocRemaining(a, .limited(max_icc_bytes)) catch null;
}

/// The Orientation tag of a TIFF block's first directory, 1 when absent.
fn orientationTag(tiff: []const u8) u8 {
    if (tiff.len < 8) return 1;
    const endian: std.lang.Endian = if (std.mem.startsWith(u8, tiff, "MM"))
        .big
    else if (std.mem.startsWith(u8, tiff, "II"))
        .little
    else
        return 1;
    if (std.mem.readInt(u16, tiff[2..4], endian) != 42) return 1;
    const directory: usize = std.mem.readInt(u32, tiff[4..8], endian);
    if (directory > tiff.len or tiff.len - directory < 2) return 1;
    const count = std.mem.readInt(u16, tiff[directory..][0..2], endian);
    var entries = tiff[directory + 2 ..];
    for (0..count) |_| {
        if (entries.len < 12) return 1;
        if (std.mem.readInt(u16, entries[0..2], endian) == 0x0112) {
            const value = std.mem.readInt(u16, entries[8..10], endian);
            return if (value >= 1 and value <= 8) @intCast(value) else 1;
        }
        entries = entries[12..];
    }
    return 1;
}

/// Whether an orientation swaps width and height.
pub fn swapsAxes(orientation: u8) bool {
    return orientation >= 5;
}

pub const Oriented = struct { pixels: []u32, w: i32, h: i32 };

/// Applies an EXIF orientation (1..8) into a new buffer.
pub fn orient(a: std.mem.Allocator, pixels: []const u32, w: i32, h: i32, orientation: u8) !Oriented {
    const sw: usize = @intCast(w);
    const sh: usize = @intCast(h);
    const swap = swapsAxes(orientation);
    const dw = if (swap) sh else sw;
    const dh = if (swap) sw else sh;
    const out = try a.alloc(u32, sw * sh);
    for (0..dh) |dy| {
        for (0..dw) |dx| {
            const sx: usize, const sy: usize = switch (orientation) {
                2 => .{ sw - 1 - dx, dy },
                3 => .{ sw - 1 - dx, sh - 1 - dy },
                4 => .{ dx, sh - 1 - dy },
                5 => .{ dy, dx },
                6 => .{ dy, sh - 1 - dx },
                7 => .{ sw - 1 - dy, sh - 1 - dx },
                8 => .{ sw - 1 - dy, dx },
                else => .{ dx, dy },
            };
            out[dy * dw + dx] = pixels[sy * sw + sx];
        }
    }
    return .{ .pixels = out, .w = @intCast(dw), .h = @intCast(dh) };
}

test "orientation is read in both byte orders and never past the block" {
    const little = "II\x2a\x00\x08\x00\x00\x00\x01\x00\x12\x01\x03\x00\x01\x00\x00\x00\x06\x00\x00\x00";
    const big = "MM\x00\x2a\x00\x00\x00\x08\x00\x01\x01\x12\x00\x03\x00\x00\x00\x01\x00\x08\x00\x00";
    try std.testing.expectEqual(@as(u8, 6), orientationTag(little));
    try std.testing.expectEqual(@as(u8, 8), orientationTag(big));
    for (0..little.len) |len| try std.testing.expectEqual(@as(u8, 1), orientationTag(little[0..len]));
    try std.testing.expectEqual(@as(u8, 1), orientationTag("II\x2a\x00\xff\xff\xff\xff\x01\x00"));
}

test "a JPEG profile is joined from its segments, and dropped when one is missing" {
    const a = std.testing.allocator;
    const second = "\xff\xe2\x00\x12ICC_PROFILE\x00\x02\x02cd";
    const first = "\xff\xe2\x00\x12ICC_PROFILE\x00\x01\x02ab";
    const both = read(a, "\xff\xd8" ++ second ++ first ++ "\xff\xda");
    defer both.deinit(a);
    try std.testing.expectEqualStrings("abcd", both.icc.?);
    try std.testing.expectEqual(null, read(a, "\xff\xd8" ++ second ++ "\xff\xda").icc);
    try std.testing.expectEqual(null, read(a, "\xff\xd8\xff\xe2\xff\xffICC").icc);
}
