//! Classic compositor thread only. No request, client or timer may open
//! this fence. A future trusted modal owner must prove retirement first.
const std = @import("std");
const worker = @import("../screenshot/worker.zig");
const Fence = @This();

blocked: bool = false,
first_allowed_job: u64 = 1,
next_job: u64 = 1,
owner: ?Watch = null,
loss: ?Cause = null,

// One compositor-thread cancellation target per closed fence. No grant,
// key handling, renewal or capture release. Device identity only revokes.
pub const Cause = enum { lock, deactivate, focus, device, end };
pub const Watch = struct {
    context: *anyopaque,
    cancel: *const fn (*anyopaque, Cause) void,
    device: ?*const anyopaque = null,
};

pub fn idle(keyboard: anytype) bool {
    for (keyboard.client_pressed) |down| if (down) return false;
    for (keyboard.grab_pressed) |serial| if (serial != 0) return false;
    return keyboard.device.toKeyboard().num_keycodes == 0 and keyboard.repeat_code == null and
        keyboard.shell_repeat == null and keyboard.switcher_code == null and keyboard.compose_target == null;
}

// Metadata veto only. The caller must supply the checked login seat. Neither
// physical topology nor this one-shot cancellation watch grants input.
pub fn candidate(self: *const Fence, comptime C: type, context: *anyopaque, device: *const anyopaque, handle: anytype, session_seat: []const u8, login_seat: []const u8) bool {
    const target = self.owner orelse return false;
    if (!self.blocked or self.loss != null or target.context != context or target.device != device or
        session_seat.len == 0 or !std.mem.eql(u8, session_seat, login_seat)) return false;
    const seat = C.libinput_device_get_seat(handle) orelse return false;
    const name = C.libinput_seat_get_physical_name(seat) orelse return false;
    return std.mem.eql(u8, std.mem.span(name), login_seat) and
        @import("../input/strict_dwt.zig").physical(C, handle, "ID_INPUT_KEYBOARD");
}

pub fn watch(self: *Fence, target: Watch) bool {
    if (!self.blocked or self.owner != null or self.loss != null) return false;
    self.owner = target;
    return true;
}

pub fn removed(self: *Fence, device: *const anyopaque) void {
    const target = self.owner orelse return;
    if (target.device == device) self.lose(.device);
}

pub fn lose(self: *Fence, cause: Cause) void {
    // Latch even before registration. Closing admission cancels other
    // producers synchronously and those callbacks can invalidate the host.
    if (!self.blocked or self.loss != null) return;
    self.loss = cause;
    const target = self.owner orelse return;
    self.owner = null;
    target.cancel(target.context, cause);
}

pub fn admitScreenshot(self: *Fence) !u64 {
    if (self.blocked) return error.AuthenticationActive;
    const job = self.next_job;
    self.next_job = @import("std").math.add(u64, job, 1) catch return error.JobExhausted;
    return job;
}

/// Snapshot the compositor's monotonically increasing job cursor BEFORE any
/// cancellation that can invoke callbacks. Never reuse a manager while a
/// fence or one of its workers is alive.
pub fn close(self: *Fence) bool {
    if (self.blocked) return false;
    self.blocked = true;
    self.first_allowed_job = self.next_job;
    return true;
}

/// One delivery point for picker, IPC and synchronous cancellation. Do not
/// transfer ownership here. WorkerPool still frees the original result.
pub fn deliver(self: *const Fence, result: worker.Result, publish: *const fn (worker.Result) void) void {
    if (!self.blocked and result.job_id >= self.first_allowed_job) return publish(result);
    if (result.client_id == null) return;
    publish(.{
        .job_id = result.job_id,
        .client_id = result.client_id,
        .request_id = result.request_id,
        .width = 0,
        .height = 0,
        .output_name = "",
        .capture_mode = "",
        .frame_seq = 0,
        .crop_applied = null,
        .err_msg = "AuthenticationActive",
    });
}
