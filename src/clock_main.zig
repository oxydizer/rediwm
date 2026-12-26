const std = @import("std");
const kit = @import("app_kit");
const alerts = @import("clock/alerts.zig");
const App = @import("clock/app.zig").App;

pub fn main(init: std.process.Init) !void {
    defer _ = kit.memory.deinit();
    defer kit.ui.text.deinit();
    defer kit.ui.shell_icons.deinit();
    kit.i18n.init(init.minimal.environ, &kit.ui.text.canDraw);
    const args = init.minimal.args.vector;
    if (args.len == 2) {
        const arg = std.mem.span(args[1]);
        if (std.mem.eql(u8, arg, "--service")) return alerts.service(init);
        if (std.mem.eql(u8, arg, "--restore-alarms")) return alerts.restore(init);
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            std.debug.print("Usage: rediwm-clock\n\nWorld Clock, Alarms, Timer and Stopwatch. Ctrl+1…4 switches pages. Ctrl+F finds a city.\n", .{});
            return;
        }
    }
    if (args.len != 1) return error.UnexpectedArgument;
    var app = try App.init(init);
    defer app.deinit();
    try kit.window.run(App, &app, init, .{
        .app_id = "rediwm-clock",
        .default_width = 860,
        .default_height = 670,
        .min_width = 440,
        .min_height = 420,
    });
}
