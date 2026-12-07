const std = @import("std");
const kit = @import("app_kit");
const App = @import("app.zig").App;

pub fn main(init: std.process.Init) !void {
    defer _ = kit.memory.deinit();
    defer kit.ui.text.deinit();
    defer kit.ui.shell_icons.deinit();
    kit.i18n.init(init.minimal.environ);
    var app: App = .{};
    defer app.deinit();
    app.refresh();
    try kit.window.run(App, &app, init, .{
        .app_id = "rediwm-disk-manager",
        .default_width = 1100,
        .default_height = 680,
        .min_width = 540,
        .min_height = 400,
    });
}
