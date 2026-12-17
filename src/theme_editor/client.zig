//! Standalone Theme Editor Wayland host: the app kit's window around `App`.
const std = @import("std");
const App = @import("app.zig").App;

pub fn run(init: std.process.Init, open_id: ?[]const u8) !void {
    var app = App.init(init.io, init.minimal.environ);
    defer app.deinit();
    app.start(open_id);
    try @import("app_kit").window.run(App, &app, init, .{
        .app_id = "rediwm-theme-editor",
        .default_width = 1320,
        .default_height = 860,
        .min_width = 1000,
        .min_height = 560,
    });
}
