const std = @import("std");
const warm = @import("warm_link.zig");

pub fn main(init: std.process.Init) !void {
    defer {
        if (@import("memory").deinit()) std.log.err("Calculator memory leaks reported above", .{});
    }
    defer @import("ui").text.deinit();
    defer @import("ui").shell_icons.deinit();
    const args = init.minimal.args.vector;
    const managed = args.len == 2 and std.mem.eql(u8, std.mem.span(args[1]), warm.argument);
    if (args.len > 1 and !managed) {
        const arg = std.mem.span(args[1]);
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            std.debug.print("Usage: rediwm-calculator\n\nCalculator for RediWM.\nType arithmetic and parentheses, then Enter or =.\nBackspace: undo digit  Escape/Delete: clear  F9: change sign\nAdd/subtract a percentage of the preceding amount: 100+5% = 105.\nMultiply/divide by a fractional rate: 100*5% = 5; 100/5% = 2000.\nCtrl+Q: close.\n", .{});
            return;
        }
        return error.UnexpectedArgument;
    }
    while (true) {
        var closed_by_server = false;
        try @import("calculator/client.zig").run(init, if (managed) &closed_by_server else null);
        if (!managed or !warm.again(closed_by_server)) break;
    }
}
