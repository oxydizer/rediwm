const std = @import("std");
const kit = @import("app_kit");
const exe = @import("platform").exe;
const App = @import("app.zig").App;

pub fn main(init: std.process.Init) !void {
    defer _ = kit.memory.deinit();
    defer kit.ui.text.deinit();
    defer kit.ui.shell_icons.deinit();
    kit.i18n.init(init.minimal.environ);
    var launcher_path: [exe.max_path]u8 = undefined;
    var files_path: [exe.max_path]u8 = undefined;
    var app: App = .{
        .launcher = exe.sibling(&launcher_path, "rediwm-msg") orelse "rediwm-msg",
        .files = exe.sibling(&files_path, "rediwm-files") orelse "rediwm-files",
    };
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
