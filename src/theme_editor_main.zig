const std = @import("std");

pub fn main(init: std.process.Init) !void {
    defer {
        if (@import("memory").deinit()) std.log.err("Theme Editor memory leaks reported above", .{});
    }
    defer @import("ui").text.deinit();
    defer @import("ui").shell_icons.deinit();
    @import("i18n").init(init.minimal.environ, &@import("ui").text.canDraw);
    const args = init.minimal.args.vector;
    var open_id: ?[]const u8 = null;
    if (args.len > 1) {
        const arg = std.mem.span(args[1]);
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            std.debug.print(
                \\Usage: rediwm-theme-editor [THEME-ID]
                \\
                \\Edit a RediWM theme pack: the Material (flat or neumorphic, the light),
                \\each item's tokens, every token, or the pack's TOML. Opens THEME-ID, or the
                \\theme in use. Built-in and system themes open as a copy; saving writes
                \\$XDG_DATA_HOME/rediwm/themes/<id>/theme.toml. "Preview session" starts a
                \\nested rediwm showing the draft, never touching the running desktop.
                \\Ctrl+S save  Ctrl+Z undo  Ctrl+Shift+Z redo  Ctrl+Page Down/Up next/previous tab
                \\
            , .{});
            return;
        }
        if (args.len > 2 or !@import("config").theme_pack.validId(arg)) return error.UnexpectedArgument;
        open_id = arg;
    }
    try @import("theme_editor/client.zig").run(init, open_id);
}
