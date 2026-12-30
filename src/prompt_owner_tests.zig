const std = @import("std");
const t = std.testing;
const Fence = @import("capture/prompt_fence.zig");
const Modal = @import("secret_service/prompt_privacy.zig").Modal(.classic);

const Host = struct {
    fence: *Fence,
    modal: *Modal,
    count: usize = 0,

    fn cancel(context: *anyopaque, cause: Fence.Cause) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.count += 1;
        self.modal.event(switch (cause) {
            .lock => .screen_locked,
            .deactivate => .suspended,
            .end => .session_ended,
            .device, .focus, .output => .compositor_lost,
        });
        // Teardown can re-enter during notification.
        self.fence.lose(.end);
    }
};

test "classic prompt owner cannot attach late or renew after cancellation" {
    var fence: Fence = .{};
    var modal = try Modal.init();
    defer modal.deinit();
    var host: Host = .{ .fence = &fence, .modal = &modal };
    const watch: Fence.Watch = .{ .context = &host, .cancel = Host.cancel };
    fence.lose(.focus);
    try t.expect(!fence.watch(watch));
    try t.expectEqual(@as(u64, 1), try fence.admitScreenshot());
    try t.expect(fence.close());
    fence.lose(.lock);
    try t.expect(!fence.watch(watch));
    try t.expectError(error.AuthenticationActive, fence.admitScreenshot());
    try t.expectEqual(0, host.count);
}

test "classic prompt synchronous host loss wipes both locked fields and keeps capture closed" {
    for (std.enums.values(Fence.Cause)) |cause| {
        var fence: Fence = .{};
        var modal = try Modal.init();
        defer modal.deinit();
        var host: Host = .{ .fence = &fence, .modal = &modal };
        var bound: u8 = 0;
        var other: u8 = 0;
        const watch: Fence.Watch = .{ .context = &host, .cancel = Host.cancel, .device = &bound };
        try t.expect(fence.close() and fence.watch(watch));
        try t.expect(!fence.watch(watch));
        const ticket = @import("secret_service/local_prompt.zig").Ticket{ .generation = 1, .mode = .setup };
        try t.expect(modal.begin(.normal_desktop, ticket, 3, 0) == null);
        modal.event(.desktop_confirmed_unlocked);
        const permit = modal.begin(.normal_desktop, ticket, 3, 0) orelse return error.NoPrompt;
        try t.expect(modal.sealed(permit, 1));
        try t.expect(modal.key(permit, .physical_seat, .password, "x", 2));
        try t.expect(modal.key(permit, .physical_seat, .confirmation, "x", 3));
        fence.removed(&other);
        try t.expect(host.count == 0 and modal.phase == .visible);
        if (cause == .device) fence.removed(&bound) else fence.lose(cause);
        try t.expect(host.count == 1 and fence.owner == null and fence.loss == cause);
        try t.expect(modal.phase == .retiring and !modal.guard.interactive);
        try t.expect(std.mem.allEqual(u8, modal.password.bytes, 0) and std.mem.allEqual(u8, modal.confirmation.bytes, 0));
        try t.expect(!modal.key(permit, .physical_seat, .password, "x", 4));
        try t.expect(!fence.watch(watch));
        try t.expectError(error.AuthenticationActive, fence.admitScreenshot());
    }
}

test "classic prompt device evidence requires current owner, seat and live registration" {
    const fixture = @import("secret_service/seat_identity_fixture.zig");
    var fence: Fence = .{};
    var modal = try Modal.init();
    defer modal.deinit();
    var host: Host = .{ .fence = &fence, .modal = &modal };
    const seat: fixture.Seat = .{ .id = 1 };
    var device: fixture.Device = .{ .seat = &seat };
    var other: fixture.Device = .{ .seat = &seat };
    const C = fixture.Udev;
    try t.expect(fence.close());
    try t.expect(!fence.candidate(C, &host, &device, &device, "seat0", "seat0"));
    try t.expect(fence.watch(.{ .context = &host, .cancel = Host.cancel, .device = &device }));
    try t.expect(fence.candidate(C, &host, &device, &device, "seat0", "seat0"));
    try t.expect(!fence.candidate(C, &other, &device, &device, "seat0", "seat0"));
    try t.expect(!fence.candidate(C, &host, &other, &other, "seat0", "seat0"));
    try t.expect(!fence.candidate(C, &host, &device, &device, "seat0", "seat1"));
    try t.expect(!fence.candidate(C, &host, &device, &device, "seat1", "seat1"));
    device.keyboard = false;
    try t.expect(!fence.candidate(C, &host, &device, &device, "seat0", "seat0"));
    device.keyboard = true;
    device.path = "/sys/devices/virtual/input/event0";
    try t.expect(!fence.candidate(C, &host, &device, &device, "seat0", "seat0"));
    device = other;
    fence.removed(&device);
    try t.expect(!fence.candidate(C, &host, &device, &device, "seat0", "seat0"));
    try t.expect(fence.blocked and host.count == 1);
}

test "classic prompt refuses an in-flight key, grab or repeat" {
    const Device = struct {
        num_keycodes: usize = 0,
        pub fn toKeyboard(self: *@This()) *@This() {
            return self;
        }
    };
    var device: Device = .{};
    var keyboard = struct {
        device: *Device,
        client_pressed: [2]bool = @splat(false),
        grab_pressed: [2]u64 = @splat(0),
        repeat_code: ?u32 = null,
        shell_repeat: ?u32 = null,
        switcher_code: ?u32 = null,
        compose_target: ?u32 = null,
    }{ .device = &device };
    try t.expect(Fence.idle(&keyboard));
    device.num_keycodes = 1;
    try t.expect(!Fence.idle(&keyboard));
    device.num_keycodes = 0;
    keyboard.client_pressed[1] = true;
    try t.expect(!Fence.idle(&keyboard));
    keyboard.client_pressed[1] = false;
    keyboard.grab_pressed[0] = 1;
    try t.expect(!Fence.idle(&keyboard));
    keyboard.grab_pressed[0] = 0;
    keyboard.repeat_code = 42;
    try t.expect(!Fence.idle(&keyboard));
}
