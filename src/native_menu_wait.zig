//! Classic Start and power wait names refer to distinct semantic families.
//! Launcher and emoji share the Start family, never the power menu.
const std = @import("std");

pub const Kind = enum { other, start, launcher, emoji, power };
pub const Painted = struct { kind: Kind = .other, epoch: u64 = 0 };

pub fn current(bar: anytype) Painted {
    return switch (bar.activeMenu()) {
        .start => .{
            .kind = if (bar.start.mode == .launcher) .launcher else .start,
            .epoch = bar.start.ime_epoch,
        },
        .emoji => .{ .kind = .emoji, .epoch = bar.emoji.ime_epoch },
        .power_menu => .{ .kind = .power, .epoch = bar.power_menu.presentation_epoch },
        else => .{},
    };
}

fn startFamily(kind: Kind) bool {
    return switch (kind) {
        .start, .launcher, .emoji => true,
        else => false,
    };
}

pub fn opened(model: Painted, painted: Painted, scene_visible: bool) bool {
    return scene_visible and startFamily(model.kind) and std.meta.eql(model, painted);
}

pub fn closed(model: Painted, painted: Painted, scene_visible: bool) bool {
    // A closed model with its old visible scene is not retired yet.
    return !startFamily(model.kind) and (!scene_visible or !startFamily(painted.kind));
}

pub fn powerOpened(model: Painted, painted: Painted, scene_visible: bool) bool {
    return scene_visible and model.kind == .power and std.meta.eql(model, painted);
}

pub fn powerClosed(model: Painted, painted: Painted, scene_visible: bool) bool {
    return model.kind != .power and (!scene_visible or painted.kind != .power);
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

test "power waits are distinct from Start, require current paint and actual retirement" {
    const t = std.testing;
    const start: Painted = .{ .kind = .start, .epoch = 1 };
    const power: Painted = .{ .kind = .power, .epoch = 1 };
    const reopened: Painted = .{ .kind = .power, .epoch = 2 };
    try t.expect(!powerOpened(power, start, true));
    try t.expect(!powerOpened(reopened, power, true));
    try t.expect(!powerOpened(power, power, false));
    try t.expect(powerOpened(power, power, true));
    try t.expect(!opened(power, power, true));
    try t.expect(closed(power, power, true));
    try t.expect(!closed(power, start, true)); // old Start still displayed
    try t.expect(!powerClosed(start, power, true)); // old power still displayed
    try t.expect(!powerClosed(power, power, false)); // model still open
    try t.expect(powerClosed(start, start, true)); // replacement actually displayed
    try t.expect(powerClosed(.{}, power, false));
}
