//! One spring-loaded folder per drag. Own the path across listing refreshes.
const std = @import("std");

const Dwell = @This();
pub const delay_ms = 1_200;
pub const frame_ms = 32;

path: ?[]u8 = null,
started: i64 = 0,
progress: ?i8 = null,

pub fn matches(self: *const Dwell, path: []const u8) bool {
    return std.mem.eql(u8, self.path orelse return false, path);
}

pub fn fraction(self: *const Dwell, path: []const u8) ?f64 {
    if (!self.matches(path)) return null;
    const percent = self.progress orelse return null;
    return @as(f64, @floatFromInt(percent)) / 100;
}

pub fn target(self: *Dwell, allocator: std.mem.Allocator, path: ?[]const u8, now: i64) bool {
    if (path) |next| {
        if (self.matches(next)) return false;
        self.clear(allocator);
        self.path = allocator.dupe(u8, next) catch return true;
        self.started = now;
        self.progress = 0;
        return true;
    }
    if (self.path == null) return false;
    self.clear(allocator);
    return true;
}

pub fn clear(self: *Dwell, allocator: std.mem.Allocator) void {
    if (self.path) |path| allocator.free(path);
    self.* = .{};
}

/// Consume the deadline once. Further motion on the same folder does not rearm.
pub fn advance(self: *Dwell, now: i64) bool {
    if (self.progress == null) return false;
    const elapsed = @max(0, now - self.started);
    if (elapsed >= delay_ms) {
        self.progress = null;
        return true;
    }
    self.progress = @intCast(@divTrunc(elapsed * 100, delay_ms));
    return false;
}

test "folder dwell is stable across motion and fires only once" {
    const a = std.testing.allocator;
    var d: Dwell = .{};
    defer d.clear(a);
    try std.testing.expect(d.target(a, "/folder", 100));
    try std.testing.expectEqual(@as(?f64, 0), d.fraction("/folder"));
    try std.testing.expect(!d.target(a, "/folder", 200));
    try std.testing.expect(!d.advance(100 + delay_ms / 2));
    try std.testing.expectEqual(@as(?f64, 0.5), d.fraction("/folder"));
    try std.testing.expectEqual(@as(?f64, null), d.fraction("/other"));
    try std.testing.expect(!d.advance(100 + delay_ms - 1));
    try std.testing.expect(d.advance(100 + delay_ms));
    try std.testing.expect(!d.advance(100 + delay_ms + 1));
    try std.testing.expect(!d.target(a, "/folder", 1_400));
    try std.testing.expect(d.target(a, "/different", 1_410));
    try std.testing.expect(!d.advance(1_490));
    try std.testing.expect(d.target(a, null, 1_500));
    try std.testing.expect(!d.advance(3_000));
}

test "listing refresh keeps an owned target and switching folders restarts the deadline" {
    const a = std.testing.allocator;
    var d: Dwell = .{};
    defer d.clear(a);

    var listing = "/one".*;
    try std.testing.expect(d.target(a, &listing, 100));
    listing[1] = 'x';
    try std.testing.expect(!d.target(a, "/one", 500));
    try std.testing.expect(!d.advance(700));
    try std.testing.expectEqual(@as(?f64, 0.5), d.fraction("/one"));

    try std.testing.expect(d.target(a, "/two", 900));
    try std.testing.expectEqual(@as(?f64, null), d.fraction("/one"));
    try std.testing.expect(!d.advance(100 + delay_ms));
    try std.testing.expectEqual(@as(?f64, 0.33), d.fraction("/two"));
    try std.testing.expect(d.advance(900 + delay_ms));
    try std.testing.expectEqual(@as(?f64, null), d.fraction("/two"));
    try std.testing.expect(d.matches("/two"));
    try std.testing.expect(d.target(a, null, 2_200));
    try std.testing.expect(d.target(a, "/two", 2_300));
    try std.testing.expect(d.advance(2_300 + delay_ms));
}
