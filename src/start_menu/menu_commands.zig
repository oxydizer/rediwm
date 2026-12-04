//! Window manager commands in the menu's search: the actions Settings lists
//! under Shortcuts, by the same titles. A query that starts with `>` lists
//! only them; any other query lists the ones it matches after the apps.

const std = @import("std");
const config = @import("config");
const keys = config.keybinds;
const fold = @import("ui").fold;
const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const catalogue = @import("../control_center/sections/shortcut_catalogue.zig");
const StartMenu = @import("StartMenu.zig");

pub const prefix = '>';

/// The text after `>`, or null when the query is not a command query.
pub fn commandQuery(query: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimStart(u8, query, " ");
    if (trimmed.len == 0 or trimmed[0] != prefix) return null;
    return std.mem.trim(u8, trimmed[1..], " ");
}

fn offered(action: keys.Action) bool {
    return switch (action) {
        // The menu is what is open; nothing to toggle.
        .toggle_start_menu, .noop => false,
        else => true,
    };
}

/// The commands matching every word of `query` (all of them for an empty
/// one), in the catalogue's order, at most `limit`.
pub fn matching(server: *Server, a: std.mem.Allocator, query: []const u8, limit: usize) []keys.Action {
    const ids = a.dupe([]const u8, server.config.shortcut_commands.keys()) catch return &.{};
    const all = catalogue.actions(a, server.config.compositor.desktop_mode, server.config.activeKeybinds(), ids) catch return &.{};
    var out: std.ArrayList(keys.Action) = .empty;
    for (all) |action| {
        if (out.items.len == limit) break;
        if (!offered(action)) continue;
        var buf: [128]u8 = undefined;
        if (matches(title(action, &buf), query)) out.append(a, action) catch break;
    }
    return out.items;
}

pub fn matches(text: []const u8, query: []const u8) bool {
    var words = std.mem.tokenizeScalar(u8, query, ' ');
    while (words.next()) |word| {
        if (std.ascii.findIgnoreCase(text, word) == null) return false;
    }
    return true;
}

pub fn title(action: keys.Action, buf: []u8) []const u8 {
    return catalogue.title(action, buf);
}

pub fn description(action: keys.Action, buf: []u8) []const u8 {
    return catalogue.description(action, buf);
}

/// The first key bound to `action`, as Settings writes it ("Super+J").
pub fn shortcut(server: *Server, a: std.mem.Allocator, action: keys.Action) []const u8 {
    for (server.config.activeKeybinds()) |bind| {
        if (keys.actionEql(bind.action, action)) return config.shortcut_save.format(a, bind) catch "";
    }
    return "";
}

/// Closes the menu, then runs the command as its shortcut would: on the
/// focused window, not the menu.
pub fn run(menu: *StartMenu, action: keys.Action) void {
    const server = menu.server;
    if (Output.fromWlr(menu.wlr_output)) |output| output.closeStartMenu();
    @import("../config_runtime/actions.zig").executeAction(server, action);
}

test "command queries start with >" {
    try std.testing.expectEqualStrings("float", commandQuery(">float").?);
    try std.testing.expectEqualStrings("", commandQuery(" > ").?);
    try std.testing.expect(commandQuery("firefox") == null);
    try std.testing.expect(commandQuery("") == null);
    try std.testing.expect(matches("Toggle Floating", "tog flo"));
    try std.testing.expect(!matches("Toggle Floating", "split"));
    try std.testing.expect(matches("Anything", ""));
}
