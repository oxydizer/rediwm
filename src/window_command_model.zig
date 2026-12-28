//! Control-band decisions. The presenter probes live layout between stages.
const std = @import("std");
const snap = @import("snap_model.zig");

pub const Intent = union(enum) { minimize, restore, layout: snap.Layout };

pub fn intent(minimized: bool, slot: anytype) ?Intent {
    if (minimized) return if (slot == .bottom) .restore else null;
    const wanted: snap.Layout = switch (slot) {
        .bottom => return .minimize,
        .center => return null,
        .top => .maximized,
        .left => .{ .tiled = .left },
        .right => .{ .tiled = .right },
        .top_left => .{ .tiled = .top_left },
        .top_right => .{ .tiled = .top_right },
        .bottom_left => .{ .tiled = .bottom_left },
        .bottom_right => .{ .tiled = .bottom_right },
    };
    return .{ .layout = wanted };
}

pub fn repeatedStrip(layout: snap.Layout, wanted: snap.Layout, current: ?snap.Tile) bool {
    return layout == .automatic and wanted == .tiled and current == wanted.tiled;
}

pub fn screenQuarter(layout: snap.Layout, float_override: ?bool, tile: snap.Tile) bool {
    return layout == .floating and (float_override orelse false) and tile != .left and tile != .right;
}

pub fn resizable(limits: anytype) bool {
    const fixed = limits.min_width > 0 and limits.min_height > 0 and limits.min_width == limits.max_width and limits.min_height == limits.max_height;
    return !fixed;
}

test "minimized controls and explicit floating quarters" {
    const Slot = enum { top_left, top, top_right, left, center, right, bottom_left, bottom, bottom_right };
    inline for (std.meta.tags(Slot)) |slot| {
        if (slot == .bottom) {
            try std.testing.expect(intent(true, slot).? == .restore);
            try std.testing.expect(intent(false, slot).? == .minimize);
        } else try std.testing.expect(intent(true, slot) == null);
    }
    try std.testing.expect(repeatedStrip(.automatic, .{ .tiled = .top_left }, .top_left));
    try std.testing.expect(!repeatedStrip(.automatic, .{ .tiled = .top_left }, .bottom_left));
    try std.testing.expect(screenQuarter(.floating, true, .bottom_right));
    try std.testing.expect(!screenQuarter(.floating, true, .right));
    try std.testing.expect(!screenQuarter(.floating, null, .top_left));
    try std.testing.expect(!resizable(.{ .min_width = 1, .min_height = 2, .max_width = 1, .max_height = 2 }));
}
