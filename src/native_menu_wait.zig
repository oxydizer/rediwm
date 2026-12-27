//! The Classic menu wait names refer to Start-family UI, not arbitrary
//! tray menus. Native launcher and emoji picker share that semantic family.
const std = @import("std");

pub const Kind = enum { other, start, launcher, emoji };
pub const Painted = struct { kind: Kind = .other, epoch: u64 = 0 };

pub fn current(bar: anytype) Painted {
    return switch (bar.activeMenu()) {
        .start => .{
            .kind = if (bar.start.mode == .launcher) .launcher else .start,
            .epoch = bar.start.ime_epoch,
        },
        .emoji => .{ .kind = .emoji, .epoch = bar.emoji.ime_epoch },
        else => .{},
    };
}

pub fn opened(model: Painted, painted: Painted, scene_visible: bool) bool {
    return scene_visible and model.kind != .other and std.meta.eql(model, painted);
}

pub fn closed(model: Painted, painted: Painted, scene_visible: bool) bool {
    // A closed model with its old visible scene is not retired yet.
    return model.kind == .other and (!scene_visible or painted.kind == .other);
}

test "menu waits fence the current painted instance and actual retirement" {
    const t = std.testing;
    const start: Painted = .{ .kind = .start, .epoch = 1 };
    const reopened: Painted = .{ .kind = .start, .epoch = 2 };
    const launcher: Painted = .{ .kind = .launcher, .epoch = 1 };
    const emoji: Painted = .{ .kind = .emoji, .epoch = 1 };
    try t.expect(!opened(start, .{}, true));
    try t.expect(!opened(start, start, false));
    try t.expect(opened(start, start, true));
    try t.expect(!opened(reopened, start, true));
    try t.expect(!opened(launcher, start, true));
    try t.expect(opened(emoji, emoji, true));
    try t.expect(!closed(.{}, start, true));
    try t.expect(closed(.{}, start, false));
    try t.expect(closed(.{}, .{}, true));
    try t.expect(!closed(emoji, emoji, false));
}
