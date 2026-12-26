// Measure first-use client texture uploads with an exact predecessor
// comparison. This does not transfer, retain, copy or mutate any GL object.
// A predecessor with successful upload is not necessarily GPU-idle.
const std = @import("std");

pub const Patch = struct {
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,
};

pub const Stats = struct {
    uploads: u64 = 0,
    bytes: u64 = 0,
    eligible: u64 = 0,
    eligible_bytes: u64 = 0,
    patch_bytes: u64 = 0,
    identical: u64 = 0,
    failed: u64 = 0,
    actual_bytes: u64 = 0,
    gpu_copy_bytes: u64 = 0,
    partial: u64 = 0,
    proofs: u64 = 0,
    proof_failed: u64 = 0,
    // Unknown, resized, never-uploaded or full-damage predecessors are
    // charged conservatively as full transfers.
    pub fn observe(self: *Stats, width: i32, height: i32, predecessor: bool, patch: Patch) void {
        if (width <= 0 or height <= 0) return;
        const bytes = @as(u64, @intCast(width)) * @as(u64, @intCast(height)) * 4;
        self.uploads +|= 1;
        self.bytes +|= bytes;
        if (!predecessor or patch.x < 0 or patch.y < 0 or patch.x > width or patch.y > height or
            patch.w < 0 or patch.h < 0 or patch.w > width - patch.x or patch.h > height - patch.y) return;
        const changed = @as(u64, @intCast(patch.w)) * @as(u64, @intCast(patch.h)) * 4;
        if (changed >= bytes) return;
        self.eligible +|= 1;
        self.eligible_bytes +|= bytes;
        self.patch_bytes +|= changed;
        if (changed == 0) self.identical +|= 1;
    }

    pub fn report(self: Stats) void {
        std.debug.print("clint-shm-actual partial={d} actual_bytes={d} gpu_copy_bytes={d} proofs={d} proof_failed={d}\n", .{ self.partial, self.actual_bytes, self.gpu_copy_bytes, self.proofs, self.proof_failed });
        std.debug.print("clint-shm-upload uploads={d} bytes={d} eligible={d} eligible_bytes={d} patch_bytes={d} identical={d} failed={d}\n", .{ self.uploads, self.bytes, self.eligible, self.eligible_bytes, self.patch_bytes, self.identical, self.failed });
    }
};

test "exact patch accounting is a conservative upper bound" {
    var stats: Stats = .{};
    stats.observe(320, 240, true, .{ .x = 304, .y = 224, .w = 16, .h = 16 });
    stats.observe(320, 240, true, .{});
    stats.observe(320, 240, false, .{ .w = 16, .h = 16 });
    stats.observe(320, 240, true, .{ .w = 320, .h = 240 });
    stats.observe(320, 240, true, .{ .x = 305, .y = 224, .w = 16, .h = 16 });
    try std.testing.expectEqual(@as(u64, 5), stats.uploads);
    try std.testing.expectEqual(@as(u64, 2), stats.eligible);
    try std.testing.expectEqual(@as(u64, 614400), stats.eligible_bytes);
    try std.testing.expectEqual(@as(u64, 1024), stats.patch_bytes);
    try std.testing.expectEqual(@as(u64, 1), stats.identical);
    try std.testing.expectEqual(@as(u64, 1536000), stats.bytes);
}
