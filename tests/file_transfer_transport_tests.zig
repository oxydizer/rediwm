//! Test-only composition of the native packet probe and mock admission service.
const std = @import("std");
const mock = @import("file_transfer_admission_mock.zig");

extern "c" fn rediwm_transport_probe_native_checks() void;
extern "c" fn rediwm_transport_probe_open(pair: *[2]c_int) void;
extern "c" fn rediwm_transport_probe_send(fd: c_int, opcode: c_int, claim: u64) c_int;
extern "c" fn rediwm_transport_probe_receive(fd: c_int, opcode: *u8, claim: *u64) c_int;
extern "c" fn rediwm_transport_probe_send_short(fd: c_int) void;

const epoch = 17;
const deadline = 50;
const dispatch_budget = 16;
const pressure_limit = 512;
const commit_opcode = 6;
const abort_opcode = 7;

const NativeSend = struct {
    fd: c_int,

    pub fn close(self: *NativeSend) void {
        if (self.fd < 0) return;
        _ = std.c.close(self.fd);
        self.fd = -1;
    }

    pub fn send(self: *NativeSend, frame: mock.Frame, mode: mock.SendMode) mock.Send {
        std.debug.assert(mode == .normal);
        if (self.fd < 0) return .backpressure;
        const opcode: c_int, const key: mock.Key = switch (frame) {
            .commit => |key| .{ commit_opcode, key },
            .abort => |key| .{ abort_opcode, key },
            else => unreachable,
        };
        std.debug.assert(key.epoch == epoch);
        return switch (rediwm_transport_probe_send(self.fd, opcode, key.sequence)) {
            0 => .accepted,
            1 => .backpressure,
            else => .ambiguous,
        };
    }
};

const Fixture = struct {
    audit: mock.Audit,
    service: mock.Service,
    ingress: mock.Channel,
    native: NativeSend,
    receive_fd: c_int,
    binding: mock.Binding,

    fn init(self: *Fixture) !void {
        self.audit = .{};
        self.service = mock.Service.init(epoch, &self.audit);
        self.binding = .{
            .origin = try self.service.openOrigin(0),
            .surface = 11,
            .device = 12,
            .offer = 13,
        };
        var sockets: [2]c_int = undefined;
        rediwm_transport_probe_open(&sockets);
        self.native = .{ .fd = sockets[0] };
        self.receive_fd = sockets[1];
        self.ingress = .{};
    }

    fn deinit(self: *Fixture) void {
        self.native.close();
        _ = std.c.close(self.receive_fd);
    }

    fn prepare(self: *Fixture, sequence: u64) !mock.Decision {
        const key: mock.Key = .{ .epoch = epoch, .sequence = sequence };
        try self.service.stage(sequence + 100);
        try self.service.prepare(key, self.binding, sequence + 100, sequence + 200);
        return .{ .key = key, .deadline = deadline };
    }

    /// The real receiver classifies each packet before the synthetic service
    /// sees it. The service models admission only after a verified commit.
    fn drainTick(self: *Fixture) bool {
        for (0..dispatch_budget) |_| {
            var opcode: u8 = undefined;
            var claim: u64 = undefined;
            switch (rediwm_transport_probe_receive(self.receive_fd, &opcode, &claim)) {
                0 => {
                    const key: mock.Key = .{ .epoch = epoch, .sequence = claim };
                    const frame: mock.Frame = if (opcode == commit_opcode) .{ .commit = key } else .{ .abort = key };
                    const accepted = self.ingress.send(frame, .normal);
                    std.debug.assert(accepted == .accepted);
                    self.ingress.drain(&self.service, 1);
                },
                1 => return false,
                else => {
                    self.ingress.close();
                    self.ingress.drain(&self.service, 1);
                    return true;
                },
            }
        }
        return false;
    }

    fn drainToEnd(self: *Fixture) !void {
        for (0..pressure_limit / dispatch_budget + 2) |_| {
            if (self.drainTick()) return;
        }
        return error.MissingEndOfChannel;
    }
};

test "native packets, bootstrap, pressure, malformed input, ancillary discard and peer exit" {
    rediwm_transport_probe_native_checks();
}

test "real complete commit send precedes mock publication and receipt without replay" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var decision = try fixture.prepare(1);
    try std.testing.expect(decision.commit(&fixture.native, deadline - 1, .normal));
    try std.testing.expectEqual(.committed, decision.state);
    try std.testing.expectEqual(mock.Receipt.pending, fixture.service.receipt(decision.key, fixture.binding));
    try std.testing.expectEqual(@as(usize, 0), fixture.audit.publications);

    try std.testing.expect(!fixture.drainTick());
    try std.testing.expectEqual(mock.Receipt{ .admitted = 1 }, fixture.service.receipt(decision.key, fixture.binding));
    try std.testing.expectEqual(@as(usize, 1), fixture.audit.publications);
    try std.testing.expectEqual(@as(u64, 101), fixture.audit.last.?.source);
    try std.testing.expectEqual(@as(u64, 201), fixture.audit.last.?.destination);

    try std.testing.expectEqual(mock.Send.accepted, fixture.native.send(.{ .commit = decision.key }, .normal));
    fixture.native.close();
    try fixture.drainToEnd();
    try std.testing.expectEqual(@as(usize, 1), fixture.audit.publications);
    try std.testing.expect(fixture.service.retireJob(decision.key));
}

test "native malformed packet discards a suffix that would otherwise publish" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var prefix = try fixture.prepare(1);
    var suffix = try fixture.prepare(2);
    try std.testing.expect(prefix.commit(&fixture.native, deadline - 1, .normal));
    rediwm_transport_probe_send_short(fixture.native.fd);
    try std.testing.expect(suffix.commit(&fixture.native, deadline - 1, .normal));
    fixture.native.close();

    try fixture.drainToEnd();
    try std.testing.expectEqual(@as(usize, 1), fixture.audit.publications);
    try std.testing.expectEqual(prefix.key, fixture.audit.last.?.key);
    try std.testing.expectEqual(@as(usize, 1), fixture.audit.unpublished_releases);
    try std.testing.expect(!fixture.service.retireJob(suffix.key));
}

test "native full channel aborts a ready claim without writing a partial commit" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var decision = try fixture.prepare(1);

    var filled = false;
    for (2..pressure_limit + 2) |sequence| {
        const key: mock.Key = .{ .epoch = epoch, .sequence = sequence };
        switch (fixture.native.send(.{ .abort = key }, .normal)) {
            .accepted => {},
            .backpressure => {
                filled = true;
                break;
            },
            .ambiguous => return error.UnexpectedSendFailure,
        }
    }
    try std.testing.expect(filled);
    try std.testing.expect(!decision.commit(&fixture.native, deadline - 1, .normal));
    try std.testing.expectEqual(.rejected, decision.state);
    try std.testing.expectEqual(@as(c_int, -1), fixture.native.fd);
    try fixture.drainToEnd();
    try std.testing.expectEqual(@as(usize, 0), fixture.audit.publications);
    try std.testing.expectEqual(@as(usize, 1), fixture.audit.unpublished_releases);
    try std.testing.expectEqual(mock.Receipt.unknown, fixture.service.receipt(decision.key, fixture.binding));
}
