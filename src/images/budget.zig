//! Admission policy for selected native PNGs and speculative image loads.
const std = @import("std");
const png = @import("../png.zig");

const mib: usize = 1024 * 1024;
/// A first conservative cap on one Images process' large-image working set.
/// A measured 8640×4320 ARGB32 raster costs about 142.4 MiB; three concurrent
/// rasters (original/edited/save or next edit) cost about 427 MiB.
const max_peak: usize = 1024 * mib;
const app_reserve: usize = 128 * mib;
const edit_copies: usize = 3;

/// Keep two thirds of available system memory outside this admission policy;
/// the cache and concurrent thumbnail thread also need room. If the platform
/// cannot measure available memory, retain the previous 32 Mi-pixel limit.
pub fn selectedPng(available: ?usize) ?png.Budget {
    const free = available orelse return null;
    const ceiling = @min(free / 3, max_peak);
    // On a constrained machine leave a proportional reserve instead of
    // refusing even tiny PNGs because the fixed reserve exceeds availability.
    const reserve = @min(app_reserve, ceiling / 4);
    const peak = ceiling - reserve;
    return .{
        .raster_bytes = peak / edit_copies,
        .peak_bytes = peak,
        .raster_copies = edit_copies,
    };
}

/// Divide the existing cache's byte limit among speculative jobs. Results
/// from one request cannot exceed the cache's capacity even before draining.
pub fn speculativeRaster(cache_bytes: usize, jobs: usize) usize {
    return if (jobs == 0) 0 else cache_bytes / jobs;
}

pub fn speculativePng(raster_bytes: usize) png.Budget {
    // Permit input/IDAT/row overhead but never a full-size speculative raster
    // over the per-job cache budget.
    return .{
        .raster_bytes = raster_bytes,
        .peak_bytes = raster_bytes +| 64 * mib,
        .raster_copies = 1,
    };
}

/// Available memory can change after an image is opened. Check large new
/// copies again before a rotation, crop or asynchronous save allocation.
pub fn ensureAdditionalRaster(pixels: usize, available: ?usize) !void {
    const bytes = std.math.mul(usize, pixels, @sizeOf(u32)) catch return error.OutOfMemory;
    if (bytes < 64 * mib) return;
    if (available) |free| {
        if (bytes > free / 3) return error.OutOfMemory;
    }
}

test "selected PNG admission reserves three full images and leaves memory outside the app" {
    const large_raster = 8640 * 4320 * @sizeOf(u32);
    const plentiful = selectedPng(8 * 1024 * mib).?;
    try std.testing.expect(plentiful.raster_bytes >= large_raster);
    try std.testing.expect(plentiful.raster_bytes * edit_copies <= plentiful.peak_bytes);
    try std.testing.expect(plentiful.peak_bytes + app_reserve <= max_peak);
    const constrained = selectedPng(512 * mib).?;
    try std.testing.expect(constrained.raster_bytes < large_raster);
    try std.testing.expect(selectedPng(64 * mib).?.raster_bytes > 0);
    try std.testing.expect(selectedPng(64 * mib).?.raster_bytes < 8 * mib);
    try std.testing.expect(selectedPng(null) == null);
}

test "speculative jobs cannot exceed retained cache budget" {
    try std.testing.expectEqual(@as(usize, 24 * mib), speculativeRaster(96 * mib, 4));
    try std.testing.expectEqual(@as(usize, 48 * mib), speculativeRaster(96 * mib, 2));
    try std.testing.expectEqual(@as(usize, 0), speculativeRaster(96 * mib, 0));
}

test "large edit copies recheck available memory without penalizing small images" {
    const pixels = 8640 * 4320;
    try ensureAdditionalRaster(pixels, 1024 * mib);
    try std.testing.expectError(error.OutOfMemory, ensureAdditionalRaster(pixels, 256 * mib));
    try ensureAdditionalRaster(64 * 64, 1024 * 1024);
    try std.testing.expectError(error.OutOfMemory, ensureAdditionalRaster(std.math.maxInt(usize), null));
}
