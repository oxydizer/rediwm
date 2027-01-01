//! Shared configured-autostart filtering. The native host also waits for
//! its verified physical session's first acknowledged frame.
const std = @import("std");

pub const Decision = enum { launch, notification_daemon, legacy_dunst, retired_desktop };

pub fn decide(command: []const u8, notification_daemon: []const u8, retired_desktop: bool) Decision {
    if (std.mem.eql(u8, command, notification_daemon)) return .notification_daemon;
    if (notification_daemon.len == 0 and std.mem.eql(u8, command, "dunst")) return .legacy_dunst;
    if (retired_desktop) return .retired_desktop;
    return .launch;
}

/// Native startup may be acknowledged only once per compositor generation.
/// Nested, unsupervised and nonprimary physical sessions must not start a
/// second copy of the user's real desktop services.
pub const Gate = struct {
    launched: bool = false,

    pub fn begin(self: *Gate, verified_primary: bool, acknowledged: bool) bool {
        if (self.launched or !verified_primary or !acknowledged) return false;
        self.launched = true;
        return true;
    }
};

pub const Launch = enum { restore_alarms, restore_flows, shell };
pub const restorations = [_]struct { kind: Launch, program: []const u8, option: []const u8 }{
    .{ .kind = .restore_alarms, .program = "rediwm-clock", .option = "--restore-alarms" },
    .{ .kind = .restore_flows, .program = "rediwm-flow", .option = "--watch" },
};
pub const Enqueue = *const fn (*anyopaque, Launch, []const u8) void;
pub const Retired = *const fn ([]const u8) bool;

/// Every admitted command, including background restoration, goes through the
/// host's owned worker queue. No launch is retried on a second acknowledgment.
pub fn dispatch(gate: *Gate, verified_primary: bool, acknowledged: bool, commands: []const []const u8, notification_daemon: []const u8, retired: Retired, context: *anyopaque, enqueue: Enqueue) void {
    if (!gate.begin(verified_primary, acknowledged)) return;
    for (restorations) |app| enqueue(context, app.kind, app.program);
    for (commands, 0..) |command, index| {
        if (command.len == 0 or decide(command, notification_daemon, retired(command)) != .launch or duplicate(commands, index)) continue;
        enqueue(context, .shell, command);
    }
}

pub fn duplicate(commands: []const []const u8, index: usize) bool {
    for (commands[0..index]) |previous| {
        if (std.mem.eql(u8, previous, commands[index])) return true;
    }
    return false;
}

test "native autostart gate requires acknowledged verified primary and runs once" {
    const t = std.testing;
    var gate: Gate = .{};
    try t.expect(!gate.begin(false, true));
    try t.expect(!gate.begin(true, false));
    try t.expect(!gate.launched);
    try t.expect(gate.begin(true, true));
    try t.expect(!gate.begin(true, true));
    try t.expect(gate.launched);
}

test "native autostart filters the same daemon and retired desktop and de-duplicates exact commands" {
    const t = std.testing;
    try t.expectEqual(Decision.notification_daemon, decide("custom-notifier", "custom-notifier", false));
    try t.expectEqual(Decision.legacy_dunst, decide("dunst", "", false));
    try t.expectEqual(Decision.retired_desktop, decide("rediwm-desktop --foo", "", true));
    try t.expectEqual(Decision.launch, decide("fcitx5 -d", "", false));
    const commands = [_][]const u8{ "fcitx5 -d", "helper", "fcitx5 -d", "fcitx5 --replace" };
    try t.expect(!duplicate(&commands, 0) and !duplicate(&commands, 1));
    try t.expect(duplicate(&commands, 2) and !duplicate(&commands, 3));
}

test "native autostart dispatch queues each eligible command after the single acknowledged login" {
    const t = std.testing;
    const Fixture = struct {
        const Self = @This();
        kinds: [4]Launch = undefined,
        commands: [4][]const u8 = undefined,
        count: usize = 0,
        fn retired(command: []const u8) bool {
            return std.mem.eql(u8, command, "retired desktop");
        }
        fn enqueue(raw: *anyopaque, kind: Launch, command: []const u8) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.kinds[self.count] = kind;
            self.commands[self.count] = command;
            self.count += 1;
        }
    };
    var fixture: Fixture = .{};
    var gate: Gate = .{};
    const commands = [_][]const u8{ "helper --start", "custom-notifier", "retired desktop", "", "helper --start", "fcitx5 -d" };
    dispatch(&gate, false, true, &commands, "custom-notifier", Fixture.retired, &fixture, Fixture.enqueue);
    dispatch(&gate, true, false, &commands, "custom-notifier", Fixture.retired, &fixture, Fixture.enqueue);
    try t.expectEqual(@as(usize, 0), fixture.count);
    dispatch(&gate, true, true, &commands, "custom-notifier", Fixture.retired, &fixture, Fixture.enqueue);
    try t.expectEqual(@as(usize, 4), fixture.count);
    try t.expectEqualSlices(Launch, &.{ .restore_alarms, .restore_flows, .shell, .shell }, fixture.kinds[0..4]);
    try t.expectEqualStrings("rediwm-clock", fixture.commands[0]);
    try t.expectEqualStrings("rediwm-flow", fixture.commands[1]);
    try t.expectEqualStrings("helper --start", fixture.commands[2]);
    try t.expectEqualStrings("fcitx5 -d", fixture.commands[3]);
    dispatch(&gate, true, true, &commands, "custom-notifier", Fixture.retired, &fixture, Fixture.enqueue);
    try t.expectEqual(@as(usize, 4), fixture.count);
}
