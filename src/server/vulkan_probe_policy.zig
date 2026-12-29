//! Narrow issue #925 diagnostic policy for the lazy availability query only.
const std = @import("std");

pub const Decision = enum { cached, skip, probe };

pub fn choose(cached: ?bool, active_gles2: bool, flag: ?[]const u8) Decision {
    if (cached != null) return .cached;
    if (active_gles2 and flag != null and std.mem.eql(u8, flag.?, "1")) return .skip;
    return .probe;
}

test "only an uncached GLES2 availability query with exact opt-in skips, once" {
    const t = std.testing;
    try t.expectEqual(Decision.skip, choose(null, true, "1"));
    for ([_]?[]const u8{ null, "", "0", "true", "01", " 1" }) |flag|
        try t.expectEqual(Decision.probe, choose(null, true, flag));
    try t.expectEqual(Decision.probe, choose(null, false, "1"));
    try t.expectEqual(Decision.cached, choose(false, true, "1"));
    try t.expectEqual(Decision.cached, choose(true, true, "1"));
}
