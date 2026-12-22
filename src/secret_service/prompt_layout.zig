//! Shared logical geometry for the noninstalled graphical prompt fixture.
//! Contains no input content, bus state or secret storage.
const std = @import("std");

pub const min_width = 400;
pub const default_width = 480;
pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    pub fn contains(self: Rect, x: f32, y: f32) bool {
        return x >= self.x and x < self.x + self.w and y >= self.y and y < self.y + self.h;
    }
    fn bottom(self: Rect) f32 {
        return self.y + self.h;
    }
};
pub fn minHeight(setup: bool) i32 {
    return if (setup) 400 else 320;
}
pub const Layout = struct {
    header: Rect,
    notice: Rect,
    first_label: Rect,
    first: Rect,
    second_label: Rect,
    second: Rect,
    feedback: Rect,
    result_card: Rect,
    cancel: Rect,
    confirm: Rect,
    close: Rect,
};

pub fn layout(width: i32, height: i32, setup: bool) Layout {
    const w: f32 = @floatFromInt(@max(min_width, width));
    const h: f32 = @floatFromInt(@max(minHeight(setup), height));
    const pad = 24;
    const inner = w - 2 * pad;
    const first: Rect = .{ .x = pad, .y = 160, .w = inner, .h = 44 };
    const second: Rect = .{ .x = pad, .y = 236, .w = inner, .h = 44 };
    const end = if (setup) second.bottom() else first.bottom();
    const footer = h - 60;
    return .{
        .header = .{ .x = pad, .y = pad, .w = inner, .h = 66 },
        .notice = .{ .x = pad, .y = 100, .w = inner, .h = 32 },
        .first_label = .{ .x = pad, .y = 138, .w = inner, .h = 20 },
        .first = first,
        .second_label = .{ .x = pad, .y = 214, .w = inner, .h = 20 },
        .second = second,
        .feedback = .{ .x = pad, .y = end + 6, .w = inner, .h = @max(0, footer - end - 12) },
        .result_card = .{ .x = pad, .y = 146, .w = inner, .h = @max(48, footer - 158) },
        .cancel = .{ .x = w - pad - 254, .y = footer, .w = 108, .h = 36 },
        .confirm = .{ .x = w - pad - 136, .y = footer, .w = 136, .h = 36 },
        .close = .{ .x = w - pad - 108, .y = footer, .w = 108, .h = 36 },
    };
}

test "setup and unlock fit their minimum-size window and hit regions do not overlap" {
    for ([_]bool{ false, true }) |setup| {
        for ([_]i32{ min_width, default_width, 720 }) |w| {
            const h = minHeight(setup);
            const g = layout(w, h, setup);
            try std.testing.expect(g.header.bottom() < g.notice.y);
            try std.testing.expect(g.notice.bottom() < g.first_label.y);
            try std.testing.expect(g.first_label.bottom() <= g.first.y);
            if (setup) {
                try std.testing.expect(g.first.bottom() < g.second_label.y);
                try std.testing.expect(g.second_label.bottom() <= g.second.y);
                try std.testing.expect(g.second.bottom() < g.feedback.y);
            } else try std.testing.expect(g.first.bottom() < g.feedback.y);
            try std.testing.expect(g.feedback.bottom() < g.cancel.y);
            try std.testing.expect(g.cancel.x + g.cancel.w < g.confirm.x);
            try std.testing.expect(g.confirm.bottom() <= @as(f32, @floatFromInt(h)));
            try std.testing.expect(g.result_card.bottom() < g.close.y);
            try std.testing.expect(g.first.contains(g.first.x + 1, g.first.y + 1));
            try std.testing.expect(!g.first.contains(g.first.x + 1, g.first.bottom()));
        }
    }
}

/// The secret is visible only while an explicit eye press is held inside
/// that eye. Leaving cancels the hold; returning does not start it again.
pub const Reveal = struct {
    pub const Field = enum { first, second };
    held: ?Field = null,

    pub fn press(self: *Reveal, field: Field, active: bool) void {
        self.held = if (active) field else null;
    }
    pub fn move(self: *Reveal, inside: ?Field) void {
        if (self.held != inside) self.clear();
    }
    pub fn clear(self: *Reveal) void {
        self.held = null;
    }
    pub fn visible(self: Reveal, field: Field) bool {
        return self.held == field;
    }
};

test "reveal is a one-field hold, not a persistent toggle" {
    var reveal: Reveal = .{};
    reveal.press(.first, false);
    try std.testing.expect(!reveal.visible(.first));
    reveal.press(.first, true);
    try std.testing.expect(reveal.visible(.first));
    try std.testing.expect(!reveal.visible(.second));
    reveal.move(.first);
    try std.testing.expect(reveal.visible(.first));
    reveal.move(null);
    reveal.move(.first);
    try std.testing.expect(!reveal.visible(.first));
    reveal.press(.second, true);
    try std.testing.expect(reveal.visible(.second));
    reveal.clear();
    try std.testing.expect(!reveal.visible(.second));
}
