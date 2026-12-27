//! Normal-map selection policy shared by both desktop backends. No focus
//! grant, surface pointers, process lookup or scene mutation belongs here.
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
