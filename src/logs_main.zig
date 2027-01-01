const std = @import("std");
const kit = @import("app_kit");
const form = @import("utility.zig");
const App = @import("logs/app.zig").App;

pub fn main(init: std.process.Init) !void {
    defer _ = kit.memory.deinit();
    defer kit.ui.text.deinit();
    defer kit.ui.shell_icons.deinit();
    kit.i18n.init(init.minimal.environ, &kit.ui.text.canDraw);
    const args = init.minimal.args.vector;
    const arg = if (args.len > 1) std.mem.span(args[1]) else "";
    if (form.eq(arg, "--help") or form.eq(arg, "-h")) {
        std.debug.print("Usage: rediwm-logs [--file JOURNAL.jsonl]\nOpen the journal or a journalctl -o json export. Ctrl+F searches messages.\n", .{});
        return;
    }
    const path = if (args.len == 3 and form.eq(arg, "--file")) std.mem.span(args[2]) else if (args.len == 1) null else return error.UnexpectedArgument;
    var app = try App.init(init, path);
    defer app.deinit();
    try form.run(init, &app);
}

test {
    _ = @import("logs/logs_tests.zig");
}
