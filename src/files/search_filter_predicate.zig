//! Worker-side predicates for the committed search intent. The caller resolves
//! relative calendar periods once, before submitting the generation.
const std = @import("std");
const Metadata = @import("io_tree.zig").Metadata;

pub const Criteria = struct {
    modified_after_ns: ?i128 = null,
    modified_before_ns: ?i128 = null,
    min_bytes: ?u64 = null,
    max_bytes: ?u64 = null,

    pub fn hasSize(self: Criteria) bool {
        return self.min_bytes != null or self.max_bytes != null;
    }

    pub fn needsMetadata(self: Criteria) bool {
        return self.hasSize() or self.modified_after_ns != null or self.modified_before_ns != null;
    }

    /// Call only after a successful no-follow stat. A link's own mtime can
    /// satisfy a date filter; size filters accept only regular files.
    pub fn matches(self: Criteria, metadata: Metadata, regular: bool) bool {
        if (self.hasSize() and !regular) return false;
        if (self.min_bytes) |min| if (metadata.size < min) return false;
        if (self.max_bytes) |max| if (metadata.size > max) return false;
        const modified_ns = @as(i128, metadata.mtime_sec) * std.time.ns_per_s + metadata.mtime_nsec;
        if (self.modified_after_ns) |after| if (modified_ns < after) return false;
        if (self.modified_before_ns) |before| if (modified_ns >= before) return false;
        return true;
    }
};

pub const Request = struct {
    query: []const u8,
    criteria: Criteria,
    recursive: bool,
    turkish: bool,
};

test "search filters combine inclusive bytes with a half-open time interval" {
    const second = std.time.ns_per_s;
    const criteria: Criteria = .{
        .modified_after_ns = -second + 500,
        .modified_before_ns = second,
        .min_bytes = 23,
        .max_bytes = 42,
    };
    try std.testing.expect(criteria.matches(.{ .size = 23, .mtime_sec = -1, .mtime_nsec = 500 }, true));
    try std.testing.expect(criteria.matches(.{ .size = 42, .mtime_nsec = second - 1 }, true));
    try std.testing.expect(!criteria.matches(.{ .size = 23, .mtime_sec = -1, .mtime_nsec = 499 }, true));
    try std.testing.expect(!criteria.matches(.{ .size = 23, .mtime_sec = 1 }, true));
    try std.testing.expect(!criteria.matches(.{ .size = 22 }, true));
    try std.testing.expect(!criteria.matches(.{ .size = 43 }, true));
    try std.testing.expect(!criteria.matches(.{ .size = 23 }, false));
    try std.testing.expect(!(@as(Criteria, .{})).needsMetadata());
}
