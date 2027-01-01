//! Private desktop IPC presentation receipt. This module does not schedule
//! frames. A backend owns a ticket only after submitting a real transaction.
const c = @import("native_scene");

/// Not a frame that the host waits for.
const nobody = @import("std").math.maxInt(u64);

pub const Ticket = extern struct {
    id: u64 = 0,
    epoch: u64 = 0,
    layout: u64 = 0,
    head: c_uint = 0,
    identity: u32 = 0,

    pub fn submit(server: *c.struct_server, head: c_uint) Ticket {
        if (head >= server.head_count or server.failed != 0) return .{};
        const host = server.desktop_input orelse return .{};
        var id: u64 = if (host.*.frame_wait_submitted) |callback| callback(host.*.context, head) else 0;
        if (id == 0) {
            if (server.output_presented == null) return .{};
            id = nobody;
        }
        return .{ .id = id, .epoch = server.capture_epoch, .layout = server.capture_layout_revision, .head = head, .identity = server.heads[head].mode.identity };
    }

    pub fn valid(self: Ticket, server: *const c.struct_server) bool {
        return self.id != 0 and server.failed == 0 and !server.capture_suspended and
            server.locker == null and self.epoch == server.capture_epoch and self.layout == server.capture_layout_revision and
            self.head < server.head_count and server.heads[self.head].mode.identity == self.identity;
    }

    pub fn presented(self: Ticket, server: *c.struct_server) void {
        if (!self.valid(server)) return;
        if (server.output_presented) |tell| tell(server, self.head);
        if (self.id == nobody) return;
        const host = server.desktop_input orelse return;
        if (host.*.frame_wait_presented) |callback| callback(host.*.context, self.id, self.head);
    }
};

test "native read IPC receipt rejects replaced output and revoked epochs" {
    const t = @import("std").testing;
    var scene: c.struct_server = .{ .head_count = 1, .capture_epoch = 2, .capture_layout_revision = 3 };
    scene.heads[0].mode.identity = 7;
    const receipt: Ticket = .{ .id = 1, .epoch = 2, .layout = 3, .identity = 7 };
    try t.expect(receipt.valid(&scene));
    scene.capture_layout_revision += 1;
    try t.expect(!receipt.valid(&scene));
    scene.capture_layout_revision -= 1;
    scene.heads[0].mode.identity = 8;
    try t.expect(!receipt.valid(&scene));
    scene.heads[0].mode.identity = 7;
    scene.capture_epoch += 1;
    try t.expect(!receipt.valid(&scene));
    scene.capture_epoch -= 1;
    scene.capture_suspended = true;
    try t.expect(!receipt.valid(&scene));
    scene.capture_suspended = false;
    scene.head_count = 0;
    try t.expect(!receipt.valid(&scene));
}
