//! Classic Wi-Fi popup layout and scan indicator state. Scene nodes, the
//! NetworkManager connection, credentials and actions stay in the host.
const std = @import("std");
const Security = @import("types.zig").Security;
const geometry = @import("../popup_geometry.zig");

pub const width: f32 = 420;
pub const header: f32 = 70;
pub const footer: f32 = 64;
pub const row_height: f32 = 64;

/// The fixed footer has one layout for painting and hit testing.
pub fn footerLayout(comptime Rect: type, height: f32) struct { separator: Rect, button: Rect } {
    return .{
        .separator = .{ .x = 20, .y = height - footer + 2, .w = width - 40, .h = 1 },
        .button = .{ .x = 22, .y = height - footer + 7, .w = width - 44, .h = 40 },
    };
}

pub const Form = struct { security: Security, connected: bool, saved: bool };

pub fn needsPassword(hidden: bool, security: Security, selected: ?Form) bool {
    if (hidden) return security != .open;
    const net = selected orelse return false;
    return (net.security == .personal or net.security == .sae) and !net.connected;
}

pub fn formHeight(hidden: bool, security: Security, security_open: bool, selected: ?Form) f32 {
    if (hidden) return @as(f32, if (security == .open) 220 else 292) + @as(f32, if (security_open) 102 else 0);
    if (selected) |net| {
        if (net.connected) return 44;
        if (net.security == .unsupported and !net.saved) return 60;
        return if (needsPassword(hidden, security, selected)) 144 else if (net.saved) 58 else 76;
    }
    return 0;
}

pub const Metrics = struct {
    factor: f32,
    content_height: f32,
    status_height: f32,
    height: f32,
    scroll: f32,
    w: i32,
    h: i32,
};

pub fn viewportHeight(height: f32, status_height: f32) f32 {
    return height - header - footer - status_height;
}

pub fn scrollLimit(content: f32, height: f32, status: f32) f32 {
    return @max(0, content - viewportHeight(height, status));
}

pub fn metrics(output_w: i32, output_h: i32, bar_height: i32, enabled: bool, count: usize, opening: f32, closing: f32, has_status: bool, scroll: f32) Metrics {
    const factor = @min(1, @min(@as(f32, @floatFromInt(@max(1, output_w - 24))) / width, @as(f32, @floatFromInt(@max(1, output_h - bar_height - 24))) / 200));
    var content = if (enabled) @as(f32, @floatFromInt(count)) * row_height + 58 + opening + closing else 110;
    if (enabled and count == 0) content += row_height;
    const status: f32 = if (enabled and has_status) 40 else 0;
    const height = @min(header + content + footer + status, @max(160, @as(f32, @floatFromInt(output_h - bar_height - 24)) / factor));
    return .{
        .factor = factor,
        .content_height = content,
        .status_height = status,
        .height = height,
        .scroll = std.math.clamp(scroll, 0, scrollLimit(content, height, status)),
        .w = @intFromFloat(@round(width * factor)),
        .h = @intFromFloat(@round(height * factor)),
    };
}

pub fn panelLeft(anchor_x: i32, anchor_w: i32, panel_w: i32, output_x: i32, output_w: i32) i32 {
    return geometry.centeredLeft(anchor_x, anchor_w, panel_w, output_x, output_w, 12);
}

pub fn panelTip(anchor_x: i32, anchor_w: i32, left: i32, factor: f32) f32 {
    return geometry.panelTip(anchor_x, anchor_w, left, factor, width);
}

/// The Classic scan map remains visible as results arrive, then fades over
/// 300 ms once the backend stops searching. Repaint only after the host
/// successfully publishes a new buffer, so failed allocation is retryable.
pub const Sonar = struct {
    step: i64 = -1,
    shown: bool = false,
    fade_start: i64 = -1,

    pub fn fading(self: Sonar) bool {
        return self.shown and self.fade_start >= 0;
    }

    pub fn sample(self: *Sonar, available: bool, searching: bool, now: i64) f32 {
        var opacity: f32 = 1;
        if (available and searching) {
            self.shown = true;
            self.fade_start = -1;
        } else if (self.shown and available) {
            if (self.fade_start < 0) self.fade_start = now;
            const progress = @as(f32, @floatFromInt(now - self.fade_start)) / 300;
            if (progress >= 1) self.shown = false else opacity = 1 - progress;
        } else {
            self.shown = false;
        }
        if (!self.shown) {
            self.step = -1;
            self.fade_start = -1;
        }
        return opacity;
    }

    pub fn nextStep(self: Sonar, now: i64, moving: bool) ?i64 {
        if (self.fading() and self.step >= 0) return null;
        const next = if (moving) @divTrunc(now, 32) else 0;
        return if (self.step == next) null else next;
    }

    pub fn phase(step: i64, moving: bool) ?f32 {
        return if (moving) @as(f32, @floatFromInt(@mod(step, 100))) / 100 else null;
    }
};

test "Classic scan map fades only after search ends, retries failed paint" {
    var state: Sonar = .{};
    try std.testing.expectEqual(@as(f32, 1), state.sample(true, true, 64));
    try std.testing.expect(state.shown and !state.fading());
    try std.testing.expectEqual(@as(?i64, 2), state.nextStep(64, true));
    try std.testing.expectEqual(@as(?i64, 2), state.nextStep(65, true));
    state.step = 2;
    try std.testing.expectEqual(@as(?i64, null), state.nextStep(65, true));
    _ = state.sample(true, false, 100);
    try std.testing.expect(state.fading());
    try std.testing.expectEqual(@as(f32, 0.5), state.sample(true, false, 250));
    try std.testing.expectEqual(@as(?i64, null), state.nextStep(250, false));
    _ = state.sample(true, true, 260);
    try std.testing.expect(state.shown and !state.fading());
    _ = state.sample(true, false, 300);
    _ = state.sample(true, false, 600);
    try std.testing.expect(!state.shown and state.step == -1 and state.fade_start == -1);
    _ = state.sample(true, true, 700);
    _ = state.sample(false, true, 701);
    try std.testing.expect(!state.shown);
}

test "Classic form and panel bounds" {
    try std.testing.expectEqual(@as(f32, 394), formHeight(true, .sae, true, null));
    try std.testing.expectEqual(@as(f32, 44), formHeight(false, .open, false, .{ .security = .personal, .connected = true, .saved = true }));
    try std.testing.expectEqual(@as(f32, 60), formHeight(false, .open, false, .{ .security = .unsupported, .connected = false, .saved = false }));
    try std.testing.expectEqual(@as(f32, 144), formHeight(false, .open, false, .{ .security = .personal, .connected = false, .saved = true }));
    const full = metrics(1920, 1080, 48, true, 0, 0, 0, false, 500);
    try std.testing.expectEqual(@as(f32, 122), full.content_height);
    try std.testing.expectEqual(@as(f32, 256), full.height);
    try std.testing.expectEqual(@as(f32, 0), full.scroll);
    const cramped = metrics(320, 240, 48, true, 8, 144, 50, true, 1000);
    try std.testing.expect(cramped.w <= 296 and cramped.scroll > 0 and cramped.scroll <= cramped.content_height);
}

test "Classic Network Settings footer stays outside the scroll viewport" {
    const Rect = struct { x: f32, y: f32, w: f32, h: f32 };
    for ([_]f32{ 160, 200, 256, 600 }) |height| {
        const layout = footerLayout(Rect, height);
        try std.testing.expectEqualDeep(Rect{ .x = 22, .y = height - 57, .w = 376, .h = 40 }, layout.button);
        try std.testing.expectEqualDeep(Rect{ .x = 20, .y = height - 62, .w = 380, .h = 1 }, layout.separator);
        for ([_]f32{ 0, 40 }) |status|
            try std.testing.expect(header + viewportHeight(height, status) + status < layout.button.y);
        try std.testing.expect(layout.button.y + layout.button.h <= height);
    }
}
