//! Logical controls shared by the Calendar painter, pointer and IPC.
const std = @import("std");

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    fn contains(self: Rect, x: f64, y: f64) bool {
        return x >= self.x and y >= self.y and x < self.x + self.w and y < self.y + self.h;
    }
};

pub const Control = enum {
    previous_month,
    next_month,
    today,

    pub fn rect(self: Control) Rect {
        return switch (self) {
            .previous_month => .{ .x = 268, .y = 112, .w = 40, .h = 40 },
            .next_month => .{ .x = 310, .y = 112, .w = 40, .h = 40 },
            .today => .{ .x = 0, .y = 0, .w = 368, .h = 100 },
        };
    }
};

pub const controls = std.enums.values(Control);

pub fn at(x: f64, y: f64) ?Control {
    for (controls) |control| {
        if (control.rect().contains(x, y)) return control;
    }
    return null;
}

test "calendar controls use half-open bounds and leave the arrow gap inert" {
    const equal = std.testing.expectEqual;
    try equal(@as(?Control, .previous_month), at(268, 112));
    try equal(@as(?Control, .next_month), at(310, 112));
    try equal(@as(?Control, .today), at(367, 99));
    try equal(null, at(308, 132));
    try equal(null, at(309, 132));
    try equal(null, at(330, 152));
    try equal(null, at(100, 100));
    try equal(null, at(-1, 30));
}
