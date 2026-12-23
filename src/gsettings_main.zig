//! GSettings access for the compositor's optional desktop integrations.
const std = @import("std");
const controls = @import("config_runtime/gtk_window_controls.zig");
const proxy = @import("network/proxy_gsettings.zig");
const bridge = @import("settings_bridge.zig");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 3) {
        const border = if (std.mem.eql(u8, args[2], "border")) true else if (std.mem.eql(u8, args[2], "buttons")) false else return error.InvalidMode;
        return controls.apply(init.io, args[1], border);
    }
    if (args.len != 2) return error.InvalidArguments;
    if (!proxy.available()) return;
    if (std.mem.eql(u8, args[1], "read-proxy")) {
        const bytes = try std.json.Stringify.valueAlloc(arena, proxy.read(), .{});
        try std.Io.File.stdout().writeStreamingAll(init.io, bytes);
    } else if (std.mem.eql(u8, args[1], "write-proxy")) {
        var buffer: [4096]u8 = undefined;
        var input = std.Io.File.stdin().readerStreaming(init.io, &buffer);
        const bytes = try input.interface.allocRemaining(arena, .limited(bridge.limit));
        const config = try bridge.decode(arena, bytes);
        proxy.write(&config);
    } else return error.InvalidMode;
}
