//! Floating policy for automatic workspace layout. The host supplies only
//! facts it owns. Defer cached app lookups and patterns until needed.
const std = @import("std");
const Floating = @This();

welcome: bool = false,
override: ?bool = null,
dialog: bool = false,
rule: ?bool = null,

pub fn decide(self: Floating, app: anytype) bool {
    if (self.welcome) return true;
    if (self.override) |value| return value;
    if (self.dialog) return true;
    if (self.rule) |value| return value;
    if (app.saved()) |value| return value;
    return app.matches();
}

test "floating precedence: window, dialog, rule, saved choice, patterns" {
    const Glob = struct {
        value: bool,
        choice: ?bool = null,
        fn saved(self: @This()) ?bool {
            return self.choice;
        }
        fn matches(self: @This()) bool {
            return self.value;
        }
    };
    const glob: Glob = .{ .value = true };
    const no_glob: Glob = .{ .value = false };
    // The window's own choice wins over everything below it.
    try std.testing.expect(!(Floating{ .override = false, .dialog = true, .rule = true }).decide(Glob{ .choice = true, .value = glob.value }));
    try std.testing.expect((Floating{ .override = true, .rule = false }).decide(Glob{ .choice = false, .value = no_glob.value }));
    // Dialogs float whatever the rules or the saved choice say.
    try std.testing.expect((Floating{ .dialog = true, .rule = false }).decide(Glob{ .choice = false, .value = no_glob.value }));
    // A rule beats the saved choice.
    try std.testing.expect(!(Floating{ .rule = false }).decide(Glob{ .choice = true, .value = glob.value }));
    try std.testing.expect((Floating{ .rule = true }).decide(Glob{ .choice = false, .value = no_glob.value }));
    // A saved choice beats the patterns, both ways.
    try std.testing.expect((Floating{}).decide(Glob{ .choice = true, .value = no_glob.value }));
    try std.testing.expect(!(Floating{}).decide(Glob{ .choice = false, .value = glob.value }));
    // Nothing else: the patterns decide.
    try std.testing.expect((Floating{}).decide(glob));
    try std.testing.expect(!(Floating{}).decide(no_glob));
    try std.testing.expect((Floating{ .welcome = true, .override = false }).decide(no_glob));
}

test "decisive facts skip both host lookups and explicit tile skips patterns" {
    const App = struct {
        lookup_allowed: bool,
        fn saved(self: @This()) ?bool {
            if (!self.lookup_allowed) unreachable;
            return false;
        }
        fn matches(_: @This()) bool {
            unreachable;
        }
    };
    try std.testing.expect(!(Floating{ .rule = false }).decide(App{ .lookup_allowed = false }));
    try std.testing.expect(!(Floating{}).decide(App{ .lookup_allowed = true }));
}
