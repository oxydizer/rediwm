//! Shared notification action placement. The reserved default occupies a compact
//! right rail; only explicit named actions consume rows. Keep original indexes.
const std = @import("std");

pub const hit_side: f32 = 44;
pub const visual_side: f32 = 32;
pub const inset: f32 = 4;
pub const glyph_scale: f32 = 0.66;

pub fn isDefault(key: []const u8) bool {
    return std.mem.eql(u8, key, "default");
}

pub const Plan = struct {
    limit: usize,
    default_index: ?usize = null,
    named_count: usize = 0,

    pub fn init(actions: anytype, max_actions: usize) Plan {
        var plan: Plan = .{ .limit = @min(actions.len, max_actions) };
        for (actions[0..plan.limit], 0..) |action, i| {
            if (isDefault(action.key)) {
                if (plan.default_index == null) plan.default_index = i;
            } else {
                plan.named_count += 1;
            }
        }
        return plan;
    }

    pub fn namedRows(plan: Plan) usize {
        return (plan.named_count + 1) / 2;
    }
};

pub fn dismissBox(card: anytype) @TypeOf(card) {
    return .{ .x = card.x + card.w - inset - hit_side, .y = card.y + inset, .w = hit_side, .h = hit_side };
}

pub fn defaultBox(card: anytype) @TypeOf(card) {
    var box = dismissBox(card);
    box.y += box.h;
    return box;
}

pub fn compactVisual(hit: anytype) @TypeOf(hit) {
    const pad = (hit_side - visual_side) / 2;
    return .{ .x = hit.x + pad, .y = hit.y + pad, .w = visual_side, .h = visual_side };
}

test "compact default shares dismiss axis and fits the base card at each density" {
    const t = std.testing;
    const Rect = struct { x: f32, y: f32, w: f32, h: f32 };
    const card: Rect = .{ .x = 14, .y = 8, .w = 440, .h = 96 };
    const x = dismissBox(card);
    const open = defaultBox(card);
    const visual = compactVisual(open);
    try t.expectEqual(x.x, open.x);
    try t.expectEqual(x.y + x.h, open.y);
    try t.expectEqual(@as(f32, 44), open.w);
    try t.expectEqual(@as(f32, 32), visual.w);
    try t.expect(open.y + open.h <= card.y + card.h - inset);
    try t.expect(visual.x > open.x and visual.y > open.y);
    for ([_]f32{ 1, 1.25, 1.5 }) |scale| {
        try t.expect(@round((x.y + x.h) * scale) <= @round(open.y * scale));
        try t.expect(@round((open.y + open.h) * scale) <= @round((card.y + card.h) * scale));
        try t.expectEqual(visual_side * scale, @round((visual.x + visual.w) * scale) - @round(visual.x * scale));
    }
}

test "default is one compact control and only named actions consume rows" {
    const t = std.testing;
    const Action = struct { key: []const u8 };
    const one = [_]Action{.{ .key = "default" }};
    const first = Plan.init(&one, 12);
    try t.expectEqual(@as(?usize, 0), first.default_index);
    try t.expectEqual(@as(usize, 0), first.namedRows());
    const mixed = [_]Action{ .{ .key = "archive" }, .{ .key = "default" }, .{ .key = "reply" }, .{ .key = "default" }, .{ .key = "review" } };
    const many = Plan.init(&mixed, 12);
    try t.expectEqual(@as(?usize, 1), many.default_index);
    try t.expectEqual(@as(usize, 3), many.named_count);
    try t.expectEqual(@as(usize, 2), many.namedRows());
    const bounded = Plan.init(&mixed, 1);
    try t.expectEqual(@as(?usize, null), bounded.default_index);
    try t.expectEqual(@as(usize, 1), bounded.named_count);
}
