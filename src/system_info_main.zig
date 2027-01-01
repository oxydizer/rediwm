//! One unprivileged inventory request per invocation. The parent owns
//! cancellation, the process group and the overall request deadline.
const std = @import("std");
const c = @import("c");
const platform = @import("platform");
const Context = @import("system_info/context.zig");
const protocol = @import("system_info/protocol.zig");
const device = @import("system_info/device.zig");
const desktop = @import("system_info/desktop.zig");
const Inventory = @import("system_info/hardware.zig");
const software = @import("system_info/software.zig");
const performance = @import("system_info/performance.zig");
const report = @import("system_info/report.zig");

fn respond(ctx: *Context) !protocol.Reply {
    var reply: protocol.Reply = .{};
    switch (ctx.request.action) {
        .copy, .export_report => return report.share(ctx.*),
        .override => if (ctx.request.tab != .overview) return error.InvalidRequest,
        .cpu, .gpu, .storage => {
            if (ctx.request.tab != .performance) return error.InvalidRequest;
            performance.run(ctx, &reply);
        },
        .load => {},
    }
    reply.groups = switch (ctx.request.tab) {
        .overview => blk: {
            try device.banner(ctx.*, &reply);
            break :blk try desktop.overview(ctx.*, try Inventory.collect(ctx.*));
        },
        .hardware => try (try Inventory.collect(ctx.*)).details(ctx.*, true),
        .graphics => try desktop.graphics(ctx.*, try Inventory.collect(ctx.*)),
        .software => try software.collect(ctx.*, try software.portal(ctx.*), true),
        .compatibility => try software.checks(ctx.*, try Inventory.collect(ctx.*), try software.portal(ctx.*)),
        .performance => try performance.collect(ctx.*),
    };
    return reply;
}

pub fn main(init: std.process.Init) !void {
    platform.process.ignoreBrokenPipes();
    platform.process.dieWithParent(.KILL);
    if (std.c.geteuid() == 0) return error.RunAsDesktopUser;
    _ = c.umask(0o077);
    const args = init.minimal.args.vector;
    if (args.len != 2) return error.Usage;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = init.minimal.environ;
    var tools = try env.createMap(a);
    try tools.put("LC_ALL", "C");
    const request = try std.json.parseFromSliceLeaky(protocol.Request, a, std.mem.span(args[1]), .{ .max_value_len = 65536 });
    // Leave time for formatting, atomic file publication and the reply pipe.
    const reply_margin_ms = 3000;
    var ctx = Context{
        .a = a,
        .io = init.io,
        .env = env,
        .tools = &tools,
        .request = request,
        .deadline_ms = platform.clock.monotonicMs() + protocol.timeoutMs(request.action) - reply_margin_ms,
    };
    const reply = try respond(&ctx);
    const bytes = try std.json.Stringify.valueAlloc(a, reply, .{});
    if (bytes.len > 4 << 20) return error.ResponseTooLarge;
    try platform.fs.writeAll(1, bytes);
}

test {
    _ = device;
    _ = desktop;
    _ = software;
    _ = performance;
    _ = report;
}
