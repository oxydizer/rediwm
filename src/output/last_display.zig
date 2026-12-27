//! For both compositors: a session must have a picture. When every connected
//! display is switched off in the settings, one is turned on anyway: usually a
//! laptop's own panel, after the monitor it was replaced by is unplugged. The
//! settings stay as they are, so it goes off again when the monitor is back.
const std = @import("std");

pub const Display = struct {
    /// The connector, like eDP-1.
    name: []const u8,
    /// On without this rule.
    on: bool,
    /// Known not to work: nothing can drive it, or it takes no mode.
    broken: bool = false,
};

/// Which of the connected displays to turn on. Null: none, because one is on
/// already or there is none.
pub fn choose(displays: []const Display, lid_closed: bool) ?usize {
    var found: ?usize = null;
    for (displays, 0..) |display, i| {
        if (display.on) return null;
        if (display.broken) continue;
        // The panel first, but not one that nobody can see.
        if (found == null or (isBuiltinPanel(display.name) != lid_closed and isBuiltinPanel(displays[found.?].name) == lid_closed)) found = i;
    }
    return found;
}

/// A laptop's own panel, by DRM connector type.
pub fn isBuiltinPanel(name: []const u8) bool {
    for ([_][]const u8{ "eDP", "LVDS", "DSI" }) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) return true;
    }
    return false;
}

test "native KMS last display stays on" {
    const t = std.testing;
    const panel: Display = .{ .name = "eDP-1", .on = false };
    const monitor: Display = .{ .name = "DP-1", .on = false };
    const other: Display = .{ .name = "HDMI-A-1", .on = false };
    try t.expectEqual(null, choose(&.{}, false));
    try t.expectEqual(null, choose(&.{ panel, .{ .name = "DP-1", .on = true } }, false));
    try t.expectEqual(0, choose(&.{panel}, false).?);
    try t.expectEqual(0, choose(&.{monitor}, false).?);
    try t.expectEqual(1, choose(&.{ monitor, panel, other }, false).?);
    try t.expectEqual(0, choose(&.{ monitor, other }, false).?);
    // The next best, if the best one cannot be driven.
    try t.expectEqual(0, choose(&.{ monitor, .{ .name = "eDP-1", .on = false, .broken = true }, other }, false).?);
    try t.expectEqual(null, choose(&.{.{ .name = "eDP-1", .on = false, .broken = true }}, false));
    // Behind a closed lid only if there is nothing else.
    try t.expectEqual(1, choose(&.{ panel, monitor, other }, true).?);
    try t.expectEqual(0, choose(&.{panel}, true).?);
}
