const std = @import("std");

pub fn main(init: std.process.Init) !void {
    defer {
        if (@import("memory").deinit()) std.log.err("Widget Factory memory leaks reported above", .{});
    }
    defer @import("ui").text.deinit();
    defer @import("ui").shell_icons.deinit();
    const args = init.minimal.args.vector;
    if (args.len > 1) {
        const arg = std.mem.span(args[1]);
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            std.debug.print("Usage: rediwm-widget-factory\n\nEvery shared RediWM control in every state, page by page, drawn with\nthe current theme. The first column takes real input.\nCtrl+Page Down/Up: next/previous page  Tab: next control  Ctrl+Q: close.\n", .{});
            return;
        }
        return error.UnexpectedArgument;
    }
    try @import("widget_factory/client.zig").run(init);
}
