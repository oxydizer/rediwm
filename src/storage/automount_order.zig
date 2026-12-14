//! Ordering state for one filesystem attachment, owned by the session coordinator.
//! All manual and automatic intents must enter the same owner before dispatch.
const std = @import("std");

pub const Order = struct {
    consumed: bool = false,
    automatic_in_flight: bool = false,
    manual_pending: usize = 0,
    manual_in_flight: bool = false,

    // Consume even when dispatch fails. Never retry this insertion.
    pub fn automatic(self: *Order) bool {
        if (self.consumed or self.manual_pending != 0) return false;
        self.consumed = true;
        self.automatic_in_flight = true;
        return true;
    }

    // Register intent before dispatch, including an Eject that may fail.
    pub fn manual(self: *Order) bool {
        if (self.manual_pending == std.math.maxInt(usize)) return false;
        self.consumed = true;
        self.manual_pending += 1;
        return true;
    }

    pub fn manualReady(self: *const Order) bool {
        return self.manual_pending != 0 and !self.automatic_in_flight and !self.manual_in_flight;
    }

    pub fn automaticDone(self: *Order) void {
        std.debug.assert(self.automatic_in_flight);
        self.automatic_in_flight = false;
    }

    pub fn beginManual(self: *Order) bool {
        if (!self.manualReady()) return false;
        self.manual_in_flight = true;
        return true;
    }

    pub fn manualDone(self: *Order) void {
        std.debug.assert(self.manual_in_flight);
        self.manual_in_flight = false;
        self.manual_pending -= 1;
    }
};

test "manual intent suppresses automatic attempt even after failure" {
    var order: Order = .{};
    try std.testing.expect(order.manual());
    try std.testing.expect(order.manualReady());
    try std.testing.expect(!order.automatic());
    try std.testing.expect(order.beginManual());
    try std.testing.expect(!order.beginManual());
    order.manualDone();
    try std.testing.expect(!order.automatic());
}

test "manual eject waits for dispatched automatic mount to settle" {
    var order: Order = .{};
    try std.testing.expect(order.automatic());
    try std.testing.expect(order.manual());
    try std.testing.expect(!order.manualReady());
    order.automaticDone();
    try std.testing.expect(order.manualReady());
    try std.testing.expect(order.beginManual());
    try std.testing.expect(!order.beginManual());
    order.manualDone();
    try std.testing.expect(!order.automatic());
}

test "manual requests serialize through completion" {
    var order: Order = .{};
    try std.testing.expect(order.manual());
    try std.testing.expect(order.manual());
    try std.testing.expect(order.beginManual());
    try std.testing.expect(!order.beginManual());
    order.manualDone();
    try std.testing.expect(order.beginManual());
    order.manualDone();
    try std.testing.expect(!order.manualReady());
    try std.testing.expect(!order.automatic());
}
