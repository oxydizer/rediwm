//! Workspace transfer and grab-strip policy. Hosts own movement and configuration.
const std = @import("std");

pub const View = enum { select, keep, keep_and_maximize };

pub fn root(top: anytype) @TypeOf(top) {
    var result = top;
    for (0..32) |_| {
        result = result.parentWindow() orelse return result;
    }
    return result;
}

pub fn carryStrip(scrolling: bool, leader: anytype, comptime isMember: anytype) bool {
    return scrolling and isMember(leader);
}

pub const Move = enum { strip, translate_then_fit, fit };

/// Called after assigning the new workspace and anchor to each owned member.
pub fn movement(member: anytype, carry: bool, translate: bool, source: anytype, destination: anytype) Move {
    if (carry and ((!member.maximized and !member.fullscreen) or member.scroll_cover)) return .strip;
    if (source) |out| {
        if (translate and out != destination) return .translate_then_fit;
    }
    return .fit;
}

pub const Fit = enum { fullscreen, maximized, tiled, zone, floating };

pub fn fit(top: anytype, comptime hasZones: anytype) Fit {
    if (top.fullscreen) return .fullscreen;
    if (top.maximized) return .maximized;
    if (top.tile != null) return .tiled;
    return if (hasZones(top)) .zone else .floating;
}

pub fn needsCheck(classic: bool, top: anytype) bool {
    return classic and top.in_world and top.layout() == .floating and !top.fullscreen and
        top.chrome_width > 0 and top.chrome_height > 0;
}

pub fn reachable(top: anytype, usable: anytype) bool {
    // Leave a grab area available even on windows that straddle two outputs.
    const x: i64 = top.x;
    const y: i64 = top.y;
    const strip = @min(top.chrome_height, @max(top.titlebarHeight(), 24));
    const overlap_x = @min(x + top.chrome_width, @as(i64, usable.x) + usable.width) - @max(x, usable.x);
    const overlap_y = @min(y + strip, @as(i64, usable.y) + usable.height) - @max(y, usable.y);
    return overlap_x >= @min(32, top.chrome_width) and overlap_y >= @min(12, strip);
}

test "a straddling title strip needs both horizontal and vertical grip" {
    const window = struct {
        x: i32 = -68,
        y: i32 = -12,
        chrome_width: i32 = 100,
        chrome_height: i32 = 60,
        pub fn titlebarHeight(_: @This()) i32 {
            return 0;
        }
    };
    const box = .{ .x = 0, .y = 0, .width = 200, .height = 100 };
    try std.testing.expect(reachable(window{}, box));
    try std.testing.expect(!reachable(window{ .x = -69 }, box));
    try std.testing.expect(!reachable(window{ .y = -13 }, box));
    try std.testing.expect(reachable(window{ .x = 0, .y = 0, .chrome_width = 16, .chrome_height = 8 }, box));
}
