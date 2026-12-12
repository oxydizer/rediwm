const std = @import("std");
const warm = @import("warm_link.zig");
const App = @import("system_monitor/app.zig").App;
pub fn main(init: std.process.Init) !void {
    @import("i18n").init(init.minimal.environ);
    defer {
        if (@import("memory").deinit()) std.log.err("System Monitor memory leaks reported above", .{});
    }
    defer @import("ui").text.deinit();
    defer @import("ui").shell_icons.deinit();
    const args = init.minimal.args.vector;
    const managed = args.len == 2 and std.mem.eql(u8, std.mem.span(args[1]), warm.argument);
    if (args.len > 1 and !managed) {
        const arg = std.mem.span(args[1]);
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            std.debug.print("Usage: rediwm-monitor\n\nSystem Monitor for RediWM.\nCtrl+F: search  Arrows: select  Delete: end process\nShift+Delete: force quit (confirmation)  Ctrl+Q: close\n", .{});
            return;
        }
        return error.UnexpectedArgument;
    }
    const worker = try @import("system_monitor/collector.zig").Worker.init(init.io);
    defer worker.deinit();
    while (true) {
        var closed_by_server = false;
        try run(init, worker, if (managed) &closed_by_server else null);
        if (!managed or !warm.again(closed_by_server)) break;
    }
}

fn run(init: std.process.Init, worker: *@import("system_monitor/collector.zig").Worker, closed_by_server: ?*bool) !void {
    var app = App.init(worker);
    defer app.deinit();
    // Hidden preparation may collect the initial table but must not wake
    // a sleeping discrete GPU. Enable optional telemetry on first focus.
    worker.allow_gpu.store(closed_by_server == null, .release);
    app.start();
    try @import("app_kit").window.run(App, &app, init, .{
        .app_id = "rediwm-monitor",
        .closed_by_server = closed_by_server,
        .on_ready = if (closed_by_server != null) warm.ready else null,
        .default_width = 1080,
        .default_height = 640,
        .min_width = 640,
        .min_height = 480,
    });
}
