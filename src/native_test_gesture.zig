//! Private IPC shares libinput's single gesture slot. Desktop navigation stays
//! in the shell. A hold reaches the current client's pointer gesture objects.
const std = @import("std");
const c = @import("native_scene");
const p = @import("ipc/protocol.zig");
const Host = @import("native_desktop.zig").Host;
const Input = @import("native_direct_input.zig").Input;
const max_delta = 4096;

pub const Lease = struct {
    owner: u64,
    epoch: u64,
    fingers: u32,
};

fn direct(host: *Host) ?*Input {
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    return @ptrCast(@alignCast(scene.direct_input_owner orelse return null));
}

pub fn available(context: *anyopaque) bool {
    const host = Host.from(context);
    if (!@import("native_test_motion.zig").fixture(host)) return false;
    _ = @import("native_ipc.zig").epoch(host) catch return false;
    const input = direct(host) orelse return false;
    return input.pointers > 0 and input.seat.server.*.failed == 0;
}

fn canFinish(input: *Input) bool {
    return switch (input.navigation orelse return false) {
        .client => true,
        .swipe => |swipe| swipe.valid(input.seat),
        .pinch => |pinch| pinch.valid(input.seat),
    };
}

pub fn revokeInvalid(host: *Host) void {
    const input = direct(host) orelse return;
    const lease = input.test_gesture orelse return;
    if (lease.epoch != input.seat.server.*.capture_epoch or !available(host)) input.endNavigation(.invalid);
}

pub fn close(context: *anyopaque, caller: u64) void {
    const input = direct(Host.from(context)) orelse return;
    const lease = input.test_gesture orelse return;
    if (lease.owner == caller) input.endNavigation(if (available(context) and lease.epoch == input.seat.server.*.capture_epoch and canFinish(input)) .cancel else .invalid);
}

pub fn dispatch(context: *anyopaque, caller: u64, action: p.Action) !p.Response {
    const host = Host.from(context);
    if (!available(context)) {
        revokeInvalid(host);
        return error.Unavailable;
    }
    const input = direct(host) orelse return error.Unavailable;
    switch (action) {
        .hold => |args| {
            if (args.phase == .update or args.fingers == 0 or args.fingers > std.math.maxInt(c_int) or
                (args.canceled and args.phase != .end)) return error.InvalidRequest;
            if (args.phase == .begin) {
                try admit(input);
                input.navigation = .{ .client = c.GESTURE_HOLD };
                input.test_gesture = .{ .owner = caller, .epoch = input.seat.server.*.capture_epoch, .fingers = args.fingers };
                c.gesture_begin(input.seat, c.GESTURE_HOLD, c.frame_time_ms(), args.fingers);
            } else {
                const lease = input.test_gesture orelse return error.NoActiveGesture;
                if (lease.owner != caller) return error.Busy;
                if (input.navigation.? != .client) return error.InvalidRequest;
                if (lease.epoch != input.seat.server.*.capture_epoch) {
                    input.endNavigation(.invalid);
                    return error.Unavailable;
                }
                input.endNavigation(if (args.canceled) .cancel else .finish);
            }
        },
        .pinch => |args| {
            if (!std.math.isFinite(args.scale) or args.scale <= 0 or (args.phase != .update and args.scale != 1)) return error.InvalidRequest;
            if (args.rotation != 0 or args.dx != 0 or args.dy != 0) return error.Unsupported;
            try transition(input, caller, true, args);
        },
        .swipe => |args| {
            if (!std.math.isFinite(args.dx) or !std.math.isFinite(args.dy) or @abs(args.dx) > max_delta or @abs(args.dy) > max_delta) return error.InvalidCoordinates;
            if ((args.phase == .update) != (args.dx != 0 or args.dy != 0)) return error.InvalidRequest;
            try transition(input, caller, false, args);
        },
        else => return error.Unsupported,
    }
    c.idle_activity(input.seat);
    return .{ .ok = .handled };
}

fn admit(input: *Input) !void {
    const seat = input.seat;
    if (input.navigation != null or input.test_keys.owner != null or input.test_button != null or input.test_scroll != null or
        input.test_dispatching or input.test_button_dispatching or input.held.any() or seat.panel_hover or
        seat.buttons != 0 or c.touch_active(&seat.touch)) return error.Busy;
}

fn transition(input: *Input, caller: u64, comptime pinch: bool, args: anytype) !void {
    if (args.canceled and args.phase != .end) return error.InvalidRequest;
    const seat = input.seat;
    if (args.phase == .begin) {
        if (if (pinch) args.fingers < 2 or args.fingers > std.math.maxInt(c_int) else args.fingers != 3) return error.InvalidRequest;
        try admit(input);
        if (!input.beginNavigation(pinch)) return error.Unavailable;
        input.test_gesture = .{ .owner = caller, .epoch = seat.server.*.capture_epoch, .fingers = args.fingers };
        return;
    }

    const lease = input.test_gesture orelse return if (input.navigation != null) error.Busy else error.NoActiveGesture;
    if (lease.owner != caller) return error.Busy;
    const active = &input.navigation.?;
    if (active.* == .client or pinch != (active.* == .pinch) or (args.fingers_supplied and args.fingers != lease.fingers)) return error.InvalidRequest;
    if (lease.epoch != seat.server.*.capture_epoch or (args.phase == .end and !canFinish(input))) {
        input.endNavigation(.invalid);
        return error.Unavailable;
    }
    if (args.phase == .end) return input.endNavigation(if (args.canceled) .cancel else .finish);
    const ok = if (pinch) active.pinch.update(seat, args.scale) else active.swipe.update(seat, args.dx, args.dy);
    if (!ok) {
        input.endNavigation(.invalid);
        return error.Unavailable;
    }
}
