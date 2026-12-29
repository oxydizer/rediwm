// One private held pointer button, with the caller and actual press epoch.
// The identity is compared only; never dereference a retired surface.
const std = @import("std");
pub const Lease = struct {
    owner: u64,
    code: u32,
    epoch: u64,
    layout: u64,
    serial: u32 = 0,
    target: usize = 0,
    root_id: u64 = 0,

    pub fn begin(owner: u64, code: u32, epoch: u64, layout: u64) !Lease {
        if (code < 0x110 or code > 0x117) return error.InvalidButton;
        return .{ .owner = owner, .code = code, .epoch = epoch, .layout = layout };
    }
    pub fn release(self: Lease, owner: u64, code: u32) !void {
        if (self.owner != owner) return error.Busy;
        if (self.code != code) return error.ButtonNotHeld;
    }
    pub fn scope(self: Lease, epoch: u64, layout: u64) bool {
        return self.epoch == epoch and self.layout == layout;
    }
    pub fn valid(self: Lease, epoch: u64, layout: u64, serial: u32, target: usize) bool {
        return self.scope(epoch, layout) and
            (self.serial == 0 or (self.serial == serial and self.target == target));
    }
};

test "native read IPC held button rejects another caller and replaced press" {
    const t = std.testing;
    try t.expectError(error.InvalidButton, Lease.begin(1, 1, 2, 3));
    var lease = try Lease.begin(7, 0x110, 2, 3);
    lease.serial = 4;
    lease.target = 5;
    try t.expectError(error.Busy, lease.release(8, 0x110));
    try t.expectError(error.ButtonNotHeld, lease.release(7, 0x111));
    try lease.release(7, 0x110);
    try t.expect(lease.valid(2, 3, 4, 5));
    try t.expect(!lease.valid(4, 3, 4, 5));
    try t.expect(!lease.valid(2, 4, 4, 5));
    try t.expect(!lease.valid(2, 3, 5, 5));
    try t.expect(!lease.valid(2, 3, 4, 6));
}
