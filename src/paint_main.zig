const std = @import("std");
const kit = @import("app_kit");
const App = @import("paint/app.zig").App;

pub fn main(init: std.process.Init) !void {
    const args = init.minimal.args.vector;
    if (args.len > 2) return error.UnexpectedArgument;
    const input = if (args.len == 2) std.mem.span(args[1]) else null;
    if (input) |path| {
        if (std.mem.eql(u8, path, "--help") or std.mem.eql(u8, path, "-h")) {
            std.debug.print("Usage: rediwm-paint [image.png|document.rpaint]\nP: pencil   B: brush   E: eraser   I: eyedropper   F10: file menu\nCtrl+Z: undo   Ctrl+Shift+Z: redo   Ctrl+N: new document   Ctrl+O: open   Ctrl+S: save project   Ctrl+E: export PNG   Ctrl+Shift+E: quick export\n", .{});
            return;
        }
    }
    defer _ = kit.memory.deinit();
    defer kit.ui.text.deinit();
    defer kit.ui.shell_icons.deinit();
    var app = try App.init(input, init.minimal.environ, init.io);
    defer app.deinit();
    try kit.window.run(App, &app, init, .{
        .app_id = "rediwm-paint",
        .default_width = 1000,
        .default_height = 680,
        .min_width = 640,
        .min_height = 430,
    });
}
