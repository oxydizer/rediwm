//! Standalone Widget Factory Wayland host: the app kit's window around `App`.
const std = @import("std");
const App = @import("app.zig").App;

pub fn run(init: std.process.Init) !void {
    var app: App = .{};
    defer app.deinit();
    try @import("app_kit").window.run(App, &app, init, .{
        .app_id = "rediwm-widget-factory",
        .default_width = 1240,
        .default_height = 820,
        .min_width = 960,
        .min_height = 480,
    });
}
