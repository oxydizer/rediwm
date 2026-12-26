//! How much memory the viewer may use for one image and for its neighbors.
const std = @import("std");

const mib: usize = 1024 * 1024;
/// The most the original, an edited copy and one being saved may take together.
const max_peak: usize = 1024 * mib;
/// For the cache, the filmstrip and the rest of the app.
const app_reserve: usize = 128 * mib;
const edit_copies: usize = 3;

/// Pixels an image on screen may have: a third of the free memory, shared by
/// the copies that editing needs. 0 when free memory is unknown. Free memory is
/// a snapshot, not a reservation.
pub fn selectedPixels(available: ?usize) usize {
    const ceiling = @min((available orelse return 0) / 3, max_peak);
    const peak = ceiling - @min(app_reserve, ceiling / 4);
    return peak / edit_copies / @sizeOf(u32);
}

/// How many neighbors the size of the shown image fit the cache together.
pub fn preloads(cache_bytes: usize, image_bytes: usize) usize {
    for ([_]usize{ 4, 2, 1 }) |count| {
        if (image_bytes <= cache_bytes / count) return count;
    }
    return 0;
}

/// Free memory can shrink after an image is opened, so check again before a
/// rotation, crop or save makes another large copy.
pub fn ensureAdditionalRaster(pixels: usize, available: ?usize) !void {
    const bytes = std.math.mul(usize, pixels, @sizeOf(u32)) catch return error.OutOfMemory;
    if (bytes < 64 * mib) return;
    if (available) |free| {
        if (bytes > free / 3) return error.OutOfMemory;
    }
}

test "free memory decides how large a shown image may be" {
    try std.testing.expect(selectedPixels(8 * 1024 * mib) >= 8640 * 4320);
    try std.testing.expect(selectedPixels(std.math.maxInt(usize)) * edit_copies * @sizeOf(u32) + app_reserve <= max_peak);
    try std.testing.expect(selectedPixels(512 * mib) < 8640 * 4320);
    try std.testing.expectEqual(@as(usize, 0), selectedPixels(null));
}

test "preloads never push each other out of the cache" {
    const cache = 96 * mib;
    try std.testing.expectEqual(@as(usize, 4), preloads(cache, 0));
    try std.testing.expectEqual(@as(usize, 2), preloads(cache, 4032 * 3024 * 4));
    try std.testing.expectEqual(@as(usize, 1), preloads(cache, 6000 * 4000 * 4));
    try std.testing.expectEqual(@as(usize, 0), preloads(cache, 8640 * 4320 * 4));
}

test "large edit copies recheck free memory without refusing small images" {
    const pixels = 8640 * 4320;
    try ensureAdditionalRaster(pixels, 1024 * mib);
    try std.testing.expectError(error.OutOfMemory, ensureAdditionalRaster(pixels, 256 * mib));
    try ensureAdditionalRaster(64 * 64, 1024 * 1024);
    try std.testing.expectError(error.OutOfMemory, ensureAdditionalRaster(std.math.maxInt(usize), null));
}
