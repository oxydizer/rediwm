//! Normal-map selection policy shared by both desktop backends. No focus
//! grant, process lookup or scene mutation belongs here.
const std = @import("std");

pub const Map = struct {
    visible: bool,
    restore_focus: bool = true,
    placeholder_focus: ?bool = null,
    rule_focus: ?bool = null,
    behind_game: bool = false,

    pub fn takesFocus(self: Map) bool {
        return self.restore_focus and self.visible and (self.placeholder_focus orelse self.rule_focus orelse !self.behind_game);
    }
};

/// A game in front keeps the keyboard when another program's window maps, as
/// under KWin, Mutter and sway; the newcomer waits behind it. Wine makes
/// whichever of its windows gets our keyboard enter the Win32 foreground, and
/// a D3D game that loses that while fullscreen minimizes itself: explorer's
/// tray window or a launcher showing up would throw the game off the screen.
/// The game's own windows still take focus: Wine sets no xdg parent, so a
/// game's message box is known only by its process.
///
/// `of` has `pid(window) ?i32` and `owner(window) ?window`.
pub fn behindGame(comptime Window: type, front: Window, new: Window, comptime of: type) bool {
    if (front == new) return false;
    if (of.pid(new)) |pid| if (of.pid(front)) |front_pid| {
        if (pid > 0 and pid == front_pid) return false;
    };
    var owner = of.owner(new);
    for (0..33) |_| {
        const candidate = owner orelse break;
        if (candidate == front) return false;
        owner = of.owner(candidate);
    }
    return true;
}

test "normal map follows visible workspace restore placeholder and explicit rule precedence" {
    const t = std.testing;
    try t.expect((Map{ .visible = true }).takesFocus());
    try t.expect(!(Map{ .visible = false, .rule_focus = true }).takesFocus());
    try t.expect(!(Map{ .visible = true, .restore_focus = false, .rule_focus = true }).takesFocus());
    try t.expect(!(Map{ .visible = true, .placeholder_focus = false, .rule_focus = true }).takesFocus());
    try t.expect((Map{ .visible = true, .placeholder_focus = true, .rule_focus = false, .behind_game = true }).takesFocus());
    try t.expect(!(Map{ .visible = true, .rule_focus = false }).takesFocus());
    try t.expect((Map{ .visible = true, .rule_focus = true, .behind_game = true }).takesFocus());
    try t.expect(!(Map{ .visible = true, .behind_game = true }).takesFocus());
}

test "only the game's own windows take focus from it" {
    const W = struct {
        process: ?i32 = null,
        parent: ?*@This() = null,
        fn pid(window: *@This()) ?i32 {
            return window.process;
        }
        fn owner(window: *@This()) ?*@This() {
            return window.parent;
        }
    };
    const t = std.testing;
    var game: W = .{ .process = 7 };
    var box: W = .{ .process = 7 };
    var launcher: W = .{ .process = 8 };
    var dialog: W = .{ .process = 9, .parent = &box };
    try t.expect(!behindGame(*W, &game, &game, W));
    try t.expect(!behindGame(*W, &game, &box, W));
    try t.expect(behindGame(*W, &game, &launcher, W));
    // Another process, but a dialog of the game, directly or not.
    try t.expect(behindGame(*W, &game, &dialog, W));
    box.parent = &game;
    try t.expect(!behindGame(*W, &game, &dialog, W));
    // Unknown processes are not the same process, and a loop of owners ends.
    var one: W = .{};
    var other: W = .{ .process = 0, .parent = &one };
    one.parent = &other;
    game.process = 0;
    try t.expect(behindGame(*W, &game, &one, W) and behindGame(*W, &game, &other, W));
}
