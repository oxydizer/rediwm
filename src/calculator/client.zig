//! Standalone Calculator Wayland host: the app kit's window around `App`.
const std = @import("std");
const App = @import("app.zig").App;

pub fn run(init: std.process.Init, closed_by_server: ?*bool) !void {
    var app: App = .{};
    defer app.deinit();
    try @import("app_kit").window.run(App, &app, init, .{
        .app_id = "rediwm-calculator",
        .closed_by_server = closed_by_server,
        .on_ready = if (closed_by_server != null) @import("../warm_link.zig").ready else null,
        .default_width = 360,
        .default_height = 500,
        .min_width = 280,
        .min_height = 420,
    });
}
