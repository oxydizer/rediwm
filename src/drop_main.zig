const std = @import("std");
const kit = @import("app_kit");
const c = kit.c;
const platform = @import("platform");
const form = @import("utility.zig");
const eq = form.eq;
const transport = @import("drop/transport.zig");
const net = transport.net;
const a = std.heap.c_allocator;

const Mode = enum { window, identity, trust, forget, serve, send };

pub fn main(init: std.process.Init) !void {
    defer _ = kit.memory.deinit();
    defer kit.ui.text.deinit();
    defer kit.ui.shell_icons.deinit();
    platform.process.ignoreBrokenPipes();
    platform.process.denyDumps() catch {};
    const env = init.minimal.environ;
    kit.i18n.init(env, &kit.ui.text.canDraw);
    const args = init.minimal.args.vector;
    var options = transport.Options{ .address = env.getPosix("REDIDROP_BIND") };
    var mode: Mode = .window;
    var phone = false;
    var pin: transport.Pin = undefined;
    var address: [:0]const u8 = "";
    var text: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) {
        const arg = std.mem.span(args[i]);
        if (!std.mem.startsWith(u8, arg, "-")) break;
        i += 1;
        if (eq(arg, "--")) break;
        if (eq(arg, "--help") or eq(arg, "-h")) {
            std.debug.print(
                \\Usage: rediwm-drop [--bind IPV4] [--name NAME] [--port NUMBER] [--text TEXT] [--] [FILE...]
                \\       rediwm-drop --identity | --trust SHA256 | --forget SHA256
                \\       rediwm-drop [options] --serve [--phone] [--] [FILE...]
                \\       rediwm-drop [options] --send IPV4:PORT SHA256 [--] [FILE...]
                \\Verify fingerprints on both computers before pairing. A phone invitation
                \\shares the current files and allows uploads for up to ten minutes.
                \\
            , .{});
            return;
        }
        if (eq(arg, "--phone")) {
            phone = true;
        } else if (eq(arg, "--serve") or eq(arg, "--identity")) {
            if (mode != .window) return error.InvalidArguments;
            mode = if (eq(arg, "--serve")) .serve else .identity;
        } else {
            if (i >= args.len) return error.MissingArgument;
            const value = std.mem.span(args[i]);
            i += 1;
            if (eq(arg, "--bind")) {
                options.address = value;
            } else if (eq(arg, "--port")) {
                options.port = try std.fmt.parseInt(u16, value, 10);
            } else if (eq(arg, "--name")) {
                options.name = value;
            } else if (eq(arg, "--text")) {
                text = value;
            } else if (mode == .window and (eq(arg, "--trust") or eq(arg, "--forget"))) {
                mode = if (eq(arg, "--trust")) .trust else .forget;
                pin = try transport.pinFrom(value);
            } else if (mode == .window and eq(arg, "--send")) {
                if (i >= args.len) return error.MissingFingerprint;
                const split = std.mem.indexOfScalar(u8, value, ':') orelse return error.InvalidAddress;
                address = try init.arena.allocator().dupeSentinel(u8, value[0..split], 0);
                options.port = try std.fmt.parseInt(u16, value[split + 1 ..], 10);
                pin = try transport.pinFrom(std.mem.span(args[i]));
                i += 1;
                mode = .send;
            } else return error.InvalidArguments;
        }
    }
    const listen = mode == .serve or mode == .window;
    if (!listen and phone) return error.InvalidArguments;
    if (!listen and mode != .send and (i != args.len or text != null)) return error.InvalidArguments;
    var service = try transport.Service.init(init, listen);
    defer service.deinit();
    if (mode == .identity) {
        try platform.fs.writeAll(c.STDOUT_FILENO, service.fingerprint());
        try platform.fs.writeAll(c.STDOUT_FILENO, "\n");
        return;
    }
    if (mode == .trust or mode == .forget) {
        if (!net.rd_trust(service.engine, &pin, mode == .trust)) return error.CannotUpdateTrust;
        return;
    }
    for (args[i..]) |arg| try service.addFile(std.mem.span(arg));
    if (text) |bytes| try service.addData("text/plain", bytes);
    if (mode == .send) {
        if (!net.rd_local(&service.network, if (options.address) |addr| addr.ptr else null)) return error.NoLocalAddress;
        var sent: usize = 0;
        try transport.check(net.rd_send(service.engine, &service.network, address.ptr, options.port, &pin, 0, &sent));
        return;
    }
    try service.bind(options);
    if (phone) try service.share();
    if (mode == .serve) return serve(&service);
    var app = @import("drop/app.zig").App.init(&service);
    defer app.deinit();
    try form.run(init, &app);
}

fn status(service: *transport.Service) !void {
    const Device = struct { address: []const u8, port: u16, fingerprint: []const u8, name: []const u8, trusted: bool };
    var peers: [transport.max_peers]Device = undefined;
    for (service.peers[0..service.count], 0..) |*peer, index| {
        peers[index] = .{
            .address = std.mem.sliceTo(&peer.address, 0),
            .port = peer.port,
            .fingerprint = &peer.pin,
            .name = std.mem.sliceTo(&peer.name, 0),
            .trusted = net.rd_trusted(service.engine, &peer.pin),
        };
    }
    const json = try std.json.Stringify.valueAlloc(a, .{
        .address = std.mem.sliceTo(&service.network.address, 0),
        .port = service.port,
        .fingerprint = service.fingerprint(),
        .invitation = std.mem.sliceTo(&service.url, 0),
        .devices = peers[0..service.count],
    }, .{});
    defer {
        std.crypto.secureZero(u8, json);
        a.free(json);
    }
    try platform.fs.writeAll(c.STDOUT_FILENO, json);
    try platform.fs.writeAll(c.STDOUT_FILENO, "\n");
}

/// Optional non-GUI operation. Control stays on the launching process's
/// standard input. No remote admin routes or bearer tokens in request paths.
fn serve(service: *transport.Service) !void {
    const input = 0;
    const discovery = 1;
    var fds = [_]c.struct_pollfd{
        .{ .fd = c.STDIN_FILENO, .events = c.POLLIN },
        .{ .fd = service.beacon, .events = c.POLLIN },
    };
    try status(service);
    var command: [64]u8 = undefined;
    var len: usize = 0;
    while (true) {
        const timeout = service.timeout(platform.clock.monotonicMs()) orelse -1;
        const result = c.poll(&fds, fds.len, @intCast(timeout));
        if (result < 0) {
            if (std.posix.errno(result) == .INTR) continue;
            return error.PollFailed;
        }
        const now = platform.clock.monotonicMs();
        _ = service.tick(now);
        if (fds[discovery].revents != 0) _ = service.readBeacons(now);
        if (fds[input].revents == 0) continue;
        var buf: [256]u8 = undefined;
        const got = c.read(c.STDIN_FILENO, &buf, buf.len);
        if (got <= 0) return;
        for (buf[0..@intCast(got)]) |ch| {
            if (ch == '\n') {
                const arg = std.mem.trim(u8, command[0..len], " \r");
                len = 0;
                if (eq(arg, "quit")) return;
                if (eq(arg, "phone")) try service.share() else if (eq(arg, "revoke")) service.stopShare() else if (!eq(arg, "status")) return error.InvalidCommand;
                try status(service);
            } else if (len < command.len) {
                command[len] = ch;
                len += 1;
            } else return error.InvalidCommand;
        }
    }
}
