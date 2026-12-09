//! Noninstalled association driver. The public Files endpoint and window
//! handle are real. The private peers and window UI are test fixtures.
const std = @import("std");
const c = @import("c");
const clock = @import("platform").clock;
const public = @import("files/io_endpoint.zig");
const files = @import("files/io_service.zig");
const native = @import("input/file_transfer_roundtrip_tests.zig");

extern "c" fn rediwm_transport_probe_send_retire_origin(c_int, u64, u64, u64) c_int;
extern "c" fn rediwm_transport_probe_receive_retire_origin(c_int, *[3]u64) c_int;
extern "c" fn rediwm_transport_probe_send_origin_ack(c_int, u64, u64, u64) c_int;
extern "c" fn rediwm_transport_probe_receive_origin_ack(c_int, *[3]u64) c_int;

const allocator = std.testing.allocator;
const control_timeout_ms = 25;
const origin_slot = 1;

const Runtime = struct {
    dir: ["/tmp/rediwm-association.XXXXXX".len:0]u8 = "/tmp/rediwm-association.XXXXXX".*,
    paths: public.Paths = undefined,

    fn init(self: *Runtime) !void {
        if (c.mkdtemp(&self.dir) == null) return error.RuntimeDirectory;
        errdefer _ = c.rmdir(&self.dir);
        self.paths = try public.Paths.init(allocator, std.mem.sliceTo(&self.dir, 0), "wayland-integration");
    }

    fn deinit(self: *Runtime) void {
        _ = c.unlink(self.paths.socket);
        _ = c.unlink(self.paths.lock);
        self.paths.deinit(allocator);
        _ = c.rmdir(&self.dir);
    }
};

const Contender = struct {
    paths: *const public.Paths,
    result: public.Claim = .standalone,

    fn run(self: *Contender) void {
        self.result = public.claim(allocator, self.paths, null);
    }

    fn close(self: *Contender) void {
        if (self.result == .instance) _ = c.close(self.result.instance);
    }
};

const PeerPair = struct {
    retained: c_int,
    child: c_int,

    fn open(socket_type: c_int) !PeerPair {
        var fds: [2]c_int = undefined;
        if (c.socketpair(c.AF_UNIX, socket_type | c.SOCK_CLOEXEC, 0, &fds) != 0) return error.OpenPair;
        return .{ .retained = fds[0], .child = fds[1] };
    }

    fn discardChild(self: *PeerPair) void {
        if (self.child < 0) return;
        _ = c.close(self.child);
        self.child = -1;
    }

    fn deinit(self: *PeerPair) void {
        self.discardChild();
        _ = c.close(self.retained);
    }

    fn expectDiscarded(self: PeerPair, previous: c_int) !void {
        try std.testing.expectEqual(std.posix.E.BADF, std.posix.errno(c.fcntl(previous, c.F_GETFD)));
        var byte: u8 = undefined;
        try std.testing.expectEqual(@as(isize, 0), c.recv(self.retained, &byte, 1, c.MSG_DONTWAIT));
    }
};

fn applyCompletion(current_attempt: ?u64, completed_attempt: u64, wayland: *PeerPair, service: *PeerPair) bool {
    if (current_attempt == completed_attempt) return true;
    wayland.discardChild();
    service.discardChild();
    return false;
}

test "Files association integration: singleton race keeps ordinary owner and forwards the launch" {
    var runtime: Runtime = .{};
    try runtime.init();
    defer runtime.deinit();
    var first: Contender = .{ .paths = &runtime.paths };
    var second: Contender = .{ .paths = &runtime.paths };
    const first_thread = try std.Thread.spawn(.{}, Contender.run, .{&first});
    const second_thread = std.Thread.spawn(.{}, Contender.run, .{&second}) catch |err| {
        first_thread.join();
        first.close();
        return err;
    };
    first_thread.join();
    second_thread.join();
    defer first.close();
    defer second.close();

    const winner, const loser = if (first.result == .instance) .{ &first, &second } else .{ &second, &first };
    try std.testing.expect(winner.result == .instance and loser.result == .handed_over);
    var endpoint: public.Endpoint = undefined;
    const listen_fd = winner.result.instance;
    winner.result = .standalone;
    try endpoint.start(allocator, listen_fd, runtime.paths.socket, null);
    defer endpoint.deinit();

    var wayland = try PeerPair.open(c.SOCK_STREAM);
    defer wayland.deinit();
    var service = try PeerPair.open(c.SOCK_SEQPACKET);
    defer service.deinit();
    const old_wayland = wayland.child;
    const old_service = service.child;

    const decision = public.claim(allocator, &runtime.paths, .{ .path = "/association-fixture" });
    try std.testing.expectEqual(public.Claim.handed_over, decision);
    try std.testing.expect(!applyCompletion(null, 1, &wayland, &service));
    try wayland.expectDiscarded(old_wayland);
    try service.expectDiscarded(old_service);
    var request = endpoint.takeOpen() orelse return error.NoForwardedWindow;
    defer request.deinit(allocator);
    try std.testing.expectEqualStrings("/association-fixture", request.dir);
    try std.testing.expect(endpoint.serving());
}

fn waitForRetirement(fd: c_int) !void {
    const deadline = clock.monotonicMs() + control_timeout_ms;
    var pending = c.struct_pollfd{ .fd = fd, .events = c.POLLIN, .revents = 0 };
    const remaining: c_int = @intCast(@max(0, deadline - clock.monotonicMs()));
    try std.testing.expectEqual(@as(c_int, 0), c.poll(&pending, 1, remaining));
    try std.testing.expect(clock.monotonicMs() >= deadline);
}

test "Files association integration: real window handle and endpoint retire with native ordered control" {
    for ([_]bool{ false, true }) |drop_ack| {
        var runtime: Runtime = .{};
        try runtime.init();
        defer runtime.deinit();
        const claim = public.claim(allocator, &runtime.paths, null);
        if (claim != .instance) return error.NoSingleton;
        var service: files.Service = .{};
        service.init() catch |err| {
            _ = c.close(claim.instance);
            return err;
        };
        defer service.deinit();
        var endpoint: public.Endpoint = undefined;
        try endpoint.start(allocator, claim.instance, runtime.paths.socket, &service);
        defer endpoint.deinit();

        var handle = try service.registerWindow();
        var handle_live = true;
        defer if (handle_live) handle.close();
        const window_id = handle.window_id;
        var fixture: native.Fixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        var association: native.Association = undefined;
        try association.init(&fixture, .managed);
        var association_live = true;
        defer if (association_live) association.deinit();
        association.window_id = window_id;
        try association.begin();
        try association.request(fixture.destination, fixture.receiving_device);
        try std.testing.expect(try association.prove(association.observed orelse return error.NoChallenge));
        try std.testing.expectEqual(.applied, association.takeAccept());
        try std.testing.expectEqual(@as(usize, 1), service.openWindowCount());

        const identity = [3]u64{ origin_slot, fixture.generation, window_id };
        const compositor_fd = association.sockets[0];
        const files_fd = association.sockets[1];
        try std.testing.expectEqual(@as(c_int, 0), rediwm_transport_probe_send_retire_origin(compositor_fd, identity[0], identity[1], identity[2]));
        var message: [3]u64 = undefined;
        try std.testing.expectEqual(@as(c_int, 0), rediwm_transport_probe_receive_retire_origin(files_fd, &message));
        try std.testing.expectEqual(identity, message);

        fixture.destination.destroy();
        try fixture.pump();
        try std.testing.expect(!association.route_live);
        handle.close();
        handle_live = false;
        try std.testing.expect(!service.isWindowOpen(window_id));
        if (drop_ack) {
            endpoint.stop();
            try waitForRetirement(compositor_fd);
        } else {
            try std.testing.expectEqual(@as(c_int, 0), rediwm_transport_probe_send_origin_ack(files_fd, identity[0], identity[1], window_id + 1));
            try std.testing.expectEqual(@as(c_int, 0), rediwm_transport_probe_receive_origin_ack(compositor_fd, &message));
            try std.testing.expect(!std.meta.eql(identity, message));
            try std.testing.expectEqual(@as(c_int, 0), rediwm_transport_probe_send_origin_ack(files_fd, identity[0], identity[1], window_id));
            try std.testing.expectEqual(@as(c_int, 0), rediwm_transport_probe_receive_origin_ack(compositor_fd, &message));
            try std.testing.expectEqual(identity, message);
            endpoint.stop();
        }
        association.deinit();
        association_live = false;
        try std.testing.expectEqual(std.posix.E.BADF, std.posix.errno(c.fcntl(compositor_fd, c.F_GETFD)));
        try std.testing.expectEqual(std.posix.E.BADF, std.posix.errno(c.fcntl(files_fd, c.F_GETFD)));
        try std.testing.expect(!endpoint.serving());
        try std.testing.expect(!service.hasQueuedCommands());
        try std.testing.expect(fixture.manager.grant == null);
        var replacement = try service.registerWindow();
        defer replacement.close();
        try std.testing.expect(replacement.window_id > window_id);
    }
}

test "Files association integration: delayed bootstrap completion drops both obsolete child peers" {
    var wayland = try PeerPair.open(c.SOCK_STREAM);
    defer wayland.deinit();
    var service = try PeerPair.open(c.SOCK_SEQPACKET);
    defer service.deinit();
    const old_wayland = wayland.child;
    const old_service = service.child;
    try std.testing.expect(applyCompletion(7, 7, &wayland, &service));
    try std.testing.expect(!applyCompletion(8, 7, &wayland, &service));
    try wayland.expectDiscarded(old_wayland);
    try service.expectDiscarded(old_service);
}
