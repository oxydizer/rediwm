//! rediwm-transfers in Zig (docs/plans/torrent-helper-zig.md). A library that
//! exports main: the system's C++ compiler links it with libtorrent.

const std = @import("std");
const c = @import("c");
const platform = @import("platform");
const engine = @import("files/torrent/engine.zig");
const helper = @import("files/torrent/helper.zig");
const placement = @import("session/scope_placement.zig");
const Failure = engine.Failure;
const Error = engine.Error;
const gpa = std.heap.c_allocator;

var stop_asked: std.posix.fd_t = -1;

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    platform.wake.signal(stop_asked);
}

fn onSignals(signals: []const std.posix.SIG, handler: std.posix.Sigaction) void {
    for (signals) |signal| std.posix.sigaction(signal, &handler, null);
}

fn env(name: [*:0]const u8) ?[]const u8 {
    return std.mem.span(std.c.getenv(name) orelse return null);
}

/// A folder of ours that nobody else can enter, and not a link to one.
fn requirePrivate(path: [:0]const u8, name: []const u8, failure: *Failure) Error!void {
    if (@import("files/torrent/storage.zig").existing(path) == .private_folder) return;
    var text: [128]u8 = undefined;
    return failure.refuse(std.fmt.bufPrint(&text, "{s} directory is not private", .{name}) catch unreachable);
}

fn makeFolders(path: [:0]u8) void {
    for (path[1..], 1..) |byte, end| {
        if (byte != '/') continue;
        path[end] = 0;
        _ = c.mkdir(path.ptr, 0o700);
        path[end] = '/';
    }
    _ = c.mkdir(path.ptr, 0o700);
}

fn listen(path: [:0]const u8, failure: *Failure) Error!std.posix.fd_t {
    var address: c.struct_sockaddr_un = std.mem.zeroes(c.struct_sockaddr_un);
    if (path.len >= address.sun_path.len) return failure.refuse("Runtime path too long");
    address.sun_family = c.AF_UNIX;
    for (path, address.sun_path[0..path.len]) |byte, *out| out.* = @bitCast(byte);
    const listener = c.socket(c.AF_UNIX, c.SOCK_SEQPACKET | c.SOCK_NONBLOCK | c.SOCK_CLOEXEC, 0);
    _ = c.unlink(path);
    if (listener < 0 or std.c.bind(listener, @ptrCast(&address), @sizeOf(c.struct_sockaddr_un)) != 0 or c.listen(listener, 16) != 0)
        return failure.refuse("Cannot listen for Files");
    return listener;
}

fn busAddress(runtime: []const u8) ![]const u8 {
    if (env("DBUS_SESSION_BUS_ADDRESS")) |address| return address;
    return std.fmt.allocPrint(gpa, "unix:path={s}/bus", .{runtime});
}

fn run(arguments: []const [*:0]const u8, failure: *Failure) Error!void {
    if (c.getuid() == 0) return failure.refuse("Transfers must run as a user");
    const runtime = try gpa.dupeSentinel(u8, env("XDG_RUNTIME_DIR") orelse return failure.refuse("Missing runtime directory"), 0);
    try requirePrivate(runtime, "Runtime", failure);
    const socket_path = try std.fmt.allocPrintSentinel(gpa, "{s}/files-transfers.sock", .{runtime}, 0);
    const lock_path = try std.fmt.allocPrintSentinel(gpa, "{s}.lock", .{socket_path}, 0);
    const lock = c.open(lock_path, c.O_CREAT | c.O_RDWR | c.O_CLOEXEC | c.O_NOFOLLOW, @as(c_uint, 0o600));
    // Another one is running: Files talks to that.
    if (lock < 0 or c.flock(lock, c.LOCK_EX | c.LOCK_NB) != 0) return;
    const listener = try listen(socket_path, failure);
    defer {
        _ = c.close(listener);
        _ = c.unlink(socket_path);
        _ = c.close(lock);
    }
    const state_dir = if (env("XDG_STATE_HOME")) |state|
        try std.fmt.allocPrintSentinel(gpa, "{s}/rediwm/transfers", .{state}, 0)
    else
        try std.fmt.allocPrintSentinel(gpa, "{s}/.local/state/rediwm/transfers", .{env("HOME") orelse ""}, 0);
    makeFolders(state_dir);
    try requirePrivate(state_dir, "Transfer state", failure);
    const bus = try busAddress(runtime);
    // Files decides about scopes, by the same rules as for the other apps it opens.
    if (arguments.len > 1 and std.mem.eql(u8, std.mem.span(arguments[1]), "--scope"))
        placement.place(bus, "transfers", c.getpid()) catch {};
    const alerts_ready = platform.wake.create() orelse return failure.refuse("Cannot create an event descriptor");
    defer _ = c.close(alerts_ready);
    stop_asked = platform.wake.create() orelse return failure.refuse("Cannot create an event descriptor");
    onSignals(&.{ .TERM, .INT }, .{ .handler = .{ .handler = onSignal }, .mask = std.posix.sigemptyset(), .flags = std.posix.SA.RESTART });
    var self: helper.Helper = .{
        .gpa = gpa,
        .turn = .init(gpa),
        .state_dir = state_dir,
        .listener = listener,
        .alerts_ready = alerts_ready,
        .stop_asked = stop_asked,
        .notifier = .init(bus),
    };
    self.notifier.auto_start = false;
    try self.run(failure);
}

export fn main(argc: c_int, argv: [*]const [*:0]const u8) c_int {
    // libtorrent 2.0 converts paths by the locale; without one a folder such as
    // "Téléchargements" becomes another folder. Only the character type: messages
    // and numbers stay as they are.
    _ = c.setlocale(c.LC_CTYPE, "");
    _ = c.umask(0o077);
    onSignals(&.{.PIPE}, .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 });
    var failure: Failure = .{};
    run(argv[0..@intCast(argc)], &failure) catch |err| {
        helper.log("Transfers: {s}", .{failure.describe(err)});
        return 1;
    };
    return 0;
}
