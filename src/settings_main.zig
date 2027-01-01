//! rediwm-settings: the Settings window and the first-run welcome.
const std = @import("std");
const app_kit = @import("app_kit");
const Host = @import("control_center/Host.zig");
const ControlCenter = @import("control_center/ControlCenter.zig");
const App = @import("control_center/app.zig").App;
const instance = @import("control_center/instance.zig");

/// The shared service clients find their owner here (`service_host.zig`).
pub const SettingsHost = Host;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

pub fn main(init: std.process.Init) !void {
    defer {
        if (@import("memory").deinit()) std.log.err("Settings memory leaks reported above", .{});
    }
    defer @import("ui").text.deinit();
    defer @import("ui").shell_icons.deinit();
    // libpulse asks the X server for its address, which would start Xwayland.
    // Emptied, not removed: `environ` below is the array libc edits in place.
    _ = setenv("DISPLAY", "", 1);
    const environ = init.minimal.environ;
    @import("i18n").init(environ, &@import("ui").text.canDraw);
    const request = instance.Request.parse(init.minimal.args.vector) orelse {
        std.debug.print(instance.usage, .{});
        return if (init.minimal.args.vector.len == 2) {} else error.UnexpectedArgument;
    };
    var single = instance.Instance.open(environ, request) orelse return;
    defer single.close();

    // The theme decides sizes before the first page is measured.
    var watch = try app_kit.settings.Settings.init(std.heap.c_allocator, environ);
    if (watch.reload(std.heap.c_allocator, init.io)) |update| update.apply();
    watch.deinit(std.heap.c_allocator);

    // The bundled cursor themes, beside the user's.
    @import("cursor_theme.zig").init(std.heap.c_allocator, init.io);
    const server = try Host.create(init.io, environ);
    defer server.destroy();
    single.attach(server);
    defer single.detach();
    const welcome = request.page == .welcome;
    const size = if (welcome) [2]i32{ 820, 800 } else [2]i32{ 960, 640 };
    const cc = try ControlCenter.create(server, size[0], size[1], welcome);
    defer cc.destroy();
    // Page selection looks its row up in the sidebar.
    cc.relayout();
    request.show(cc);
    var app: App = .{ .w = size[0], .h = size[1], .server = server, .cc = cc, .single = &single };
    app.momentum_path = environ.getPosix("REDIWM_NATIVE_TOUCHPAD_PHYSICS");
    defer app.deinitMomentum();
    try app_kit.window.run(App, &app, init, .{
        .app_id = if (welcome) "rediwm-welcome" else "rediwm-settings",
        .default_width = size[0],
        .default_height = size[1],
        .output_margin = .{ 48, 140 },
        .min_width = ControlCenter.min_width,
        .min_height = ControlCenter.min_height,
    });
    // Another launch must get a window of its own from here on. While a proxy is
    // being stored it waits for that, so it never shows or changes an old one.
    single.detach();
    if (!server.proxy_saving) single.close();
    cc.flushSliderLive();
    server.finishSaves();
}
