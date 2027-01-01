const std = @import("std");
const kit = @import("app_kit");
const form = @import("utility.zig");
const catalog = @import("fonts/catalog.zig");
const a = std.heap.c_allocator;

pub fn main(init: std.process.Init) !void {
    defer _ = kit.memory.deinit();
    defer kit.ui.text.deinit();
    defer kit.ui.shell_icons.deinit();
    kit.i18n.init(init.minimal.environ, &kit.ui.text.canDraw);
    const args = init.minimal.args.vector;
    const arg = if (args.len > 1) std.mem.span(args[1]) else "";
    if (form.eq(arg, "--help") or form.eq(arg, "-h")) {
        std.debug.print("Usage: rediwm-fonts [FILE] | --list [FILTER] | --install FILE...\n", .{});
        return;
    }
    if (form.eq(arg, "--list") and args.len <= 3) {
        const query = if (args.len == 3) std.mem.span(args[2]) else "";
        var library = try catalog.Catalog.init();
        defer library.deinit();
        var buffer: [4096]u8 = undefined;
        var writer = std.Io.File.stdout().writer(init.io, &buffer);
        for (library.faces.items) |face| {
            if (face.matches(query)) try writer.interface.print("{s}\t{s}\t{s}\t{d}\n", .{ face.family, face.style, face.path, face.index });
        }
        try writer.interface.flush();
        return;
    }
    if (form.eq(arg, "--install") and args.len >= 3) {
        for (args[2..]) |raw| {
            var file = try catalog.Candidate.init(init.io, std.mem.span(raw));
            defer file.deinit();
            const path = try file.install(init.io, init.minimal.environ);
            defer a.free(path);
            std.debug.print("Installed {s}\n", .{path});
        }
        return;
    }
    if (args.len > 2 or std.mem.startsWith(u8, arg, "-")) return error.InvalidArguments;
    var app = try @import("fonts/app.zig").App.init(init);
    defer app.deinit();
    if (args.len == 2) try app.stage(arg);
    try form.run(init, &app);
}
