//! Client-owned chrome is the safe default until SSD is actually negotiated.
//! Offering a tab-strip global alone never transfers titlebar ownership.
const std = @import("std");

pub const Mode = enum {
    unknown,
    client_side,
    server_side,

    pub fn negotiated(mode: anytype) Mode {
        return switch (mode) {
            .server_side => .server_side,
            .client_side => .client_side,
            else => .client_side,
        };
    }

    pub fn wantsCsd(self: Mode) bool {
        return self != .server_side;
    }

    pub fn serverTabs(self: Mode, strip_attached: bool, enabled: bool) bool {
        return enabled and strip_attached and self == .server_side;
    }
};

/// Only actual application-owned chrome may host local header tabs. A
/// server-side titlebar without the private strip must not hide local tabs.
pub const Tabs = enum { none, server, client_header, content };
pub fn tabs(mode: Mode, strip_attached: bool, enabled: bool, fullscreen: bool) Tabs {
    if (!enabled) return .none;
    if (fullscreen) return .content;
    if (mode.serverTabs(strip_attached, true)) return .server;
    return if (mode.wantsCsd()) .client_header else .content;
}

/// Both server and client chrome take their logical height from the same
/// theme metric. Output scale is applied only during rasterization.
pub fn headerHeight(mode: Mode, fullscreen: bool) i32 {
    return if (mode.wantsCsd() and !fullscreen) (@import("window_chrome.zig").Metrics{}).titlebarHeight() else 0;
}

/// Reserve the existing close/control rectangle and an always-draggable gap.
pub const header_tabs_left: f64 = 6.0; // keep the existing 6px CSD resize edge
pub fn headerTabsWidth(window_width: i32, controls_left: f64) f64 {
    const width = @as(f64, @floatFromInt(@max(0, window_width)));
    return @max(0, @min(width, controls_left) - 48.0 - header_tabs_left);
}

/// A client chrome press and its release are not content input. The owner
/// survives a move, resize, or a change in tab selection until release/leave.
pub const Primary = struct {
    owned: bool = false,
    pub fn claim(self: *Primary) void {
        self.owned = true;
    }
    pub fn release(self: *Primary) bool {
        const was = self.owned;
        self.owned = false;
        return was;
    }
};

test "unnegotiated or CSD keeps the client titlebar and never claims SSD tabs" {
    const t = std.testing;
    for ([_]Mode{ .unknown, .client_side }) |mode| {
        try t.expect(mode.wantsCsd());
        try t.expect(!mode.serverTabs(true, true));
        try t.expectEqual(Tabs.client_header, tabs(mode, true, true, false));
        try t.expectEqual(Tabs.client_header, tabs(mode, false, true, false));
    }
    const Wire = enum(u32) { client_side, server_side, _ };
    try t.expectEqual(Mode.server_side, Mode.negotiated(Wire.server_side));
    try t.expectEqual(Mode.client_side, Mode.negotiated(Wire.client_side));
    try t.expectEqual(Mode.client_side, Mode.negotiated(@as(Wire, @fromBackingInt(@intCast(9)))));
    try t.expect(!Mode.server_side.wantsCsd());
    try t.expectEqual(Tabs.server, tabs(.server_side, true, true, false));
    try t.expectEqual(Tabs.content, tabs(.server_side, false, true, false));
    try t.expectEqual(Tabs.content, tabs(.server_side, true, true, true));
    try t.expectEqual(Tabs.none, tabs(.client_side, false, false, false));
}
test "local titlebar tabs never overlap controls or the drag area" {
    const t = std.testing;
    try t.expectEqual(@as(f64, 714), headerTabsWidth(800, 768));
    try t.expectEqual(@as(f64, 0), headerTabsWidth(40, 8));
    try t.expectEqual(@as(f64, 0), headerTabsWidth(-1, -1));
    try t.expectEqual(@as(f64, 346), headerTabsWidth(400, 900));
}
test "client chrome owns a complete primary press pair" {
    var state: Primary = .{};
    try std.testing.expect(!state.release());
    state.claim();
    try std.testing.expect(state.owned);
    try std.testing.expect(state.release());
    try std.testing.expect(!state.owned and !state.release());
}

test "CSD uses configured Classic logical height, never output raster scale" {
    const t = std.testing;
    const theme = @import("theme.zig");
    const saved = theme.global.chrome_height;
    defer theme.global.chrome_height = saved;
    for ([_]i32{ 32, 46, 64 }) |height| {
        theme.global.chrome_height = @floatFromInt(height);
        try t.expectEqual(height, headerHeight(.unknown, false));
        try t.expectEqual(height, headerHeight(.client_side, false));
        try t.expectEqual(@as(i32, 0), headerHeight(.server_side, false));
        try t.expectEqual(@as(i32, 0), headerHeight(.client_side, true));
    }
}
