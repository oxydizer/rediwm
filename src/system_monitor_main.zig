const std = @import("std");
const App = @import("system_monitor/app.zig").App;
pub fn main(init: std.process.Init) !void {
    @import("i18n").init(init.minimal.environ, &@import("ui").text.canDraw);
    defer {
        if (@import("memory").deinit()) std.log.err("System Monitor memory leaks reported above", .{});
    }
    defer @import("ui").text.deinit();
    defer @import("ui").shell_icons.deinit();
    const args = init.minimal.args.vector;
    if (args.len > 1) {
        const arg = std.mem.span(args[1]);
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            std.debug.print("Usage: rediwm-monitor\n\nSystem Monitor for RediWM.\nCtrl+F: search  Arrows: select  Delete: end process\nShift+Delete: force quit (confirmation)  Ctrl+Q: close\n", .{});
            return;
        }
        return error.UnexpectedArgument;
    }
    var app = try App.init(init.io);
    defer app.deinit();
    app.start();
    try @import("app_kit").window.run(App, &app, init, .{
        .app_id = "rediwm-monitor",
        .default_width = 1080,
        .default_height = 640,
        .min_width = 640,
        .min_height = 480,
    });
}
