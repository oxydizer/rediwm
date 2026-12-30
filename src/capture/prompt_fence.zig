//! Classic compositor thread only. No request, client or timer may open
//! this fence. A future trusted modal owner must prove retirement first.
const std = @import("std");
const worker = @import("../screenshot/worker.zig");
const Fence = @This();
pub const Presentation = @import("prompt_presentation.zig");
pub const Lease = @import("prompt_lease.zig");

blocked: bool = false,
first_allowed_job: u64 = 1,
next_job: u64 = 1,
owner: ?Watch = null,
loss: ?Cause = null,
lease: ?Lease = null,
presentation: ?*Presentation = null,
// Detached authority must not turn an already queued ordinary frame into
// a clean replacement. No production retirement/reopen path exists yet.
output_retiring: bool = false,
retirement_lost: bool = false,
replacement: ?*Presentation.Replacement = null,
roster: @import("../input/prompt_roster.zig") = .{},

pub fn leaveSeat(self: *Fence, terminal: bool) void {
    self.invalidateLease();
    self.roster.leave(terminal);
}

pub fn enterSeat(self: *Fence, seat: *const anyopaque, name: []const u8) void {
    self.invalidateLease();
    self.roster.enter(seat, name);
}

pub fn keyboardAdded(self: *Fence, comptime C: type, seat: *const anyopaque, device: *const anyopaque, handle: anytype) void {
    self.invalidateLease();
    self.roster.add(C, seat, device, handle);
}

pub fn invalidateLease(self: *Fence) void {
    self.detach(.output);
}

// Capture inhibition by itself never suppresses ordinary display updates.
pub fn ordinaryAllowed(self: *const Fence) bool {
    if (self.output_retiring or self.lease != null) return false;
    if (self.presentation) |ledger| return !ledger.output_transaction;
    return true;
}

// Recheck at every real submission, including retries after testState and
// deferred completions. A caller cannot label ordinary state as protected.
pub fn commitOrdinary(self: *const Fence, output: anytype, state: *const @import("wlroots").Output.State) bool {
    if (!self.ordinaryAllowed()) return false;
    return output.commitState(state);
}

fn detach(self: *Fence, cause: Cause) void {
    if (self.output_retiring) {
        self.retirement_lost = true;
        const clean = self.replacement;
        self.replacement = null;
        if (clean) |item| item.cancel();
    }
    if (!self.ordinaryAllowed()) self.output_retiring = true;
    const detached = self.presentation;
    self.presentation = null;
    if (self.lease != null) self.lease = null;
    // Detach first. Releasing the last producer reference can run listeners.
    if (detached) |ledger| {
        const cancel = ledger.output_transaction and self.blocked and self.loss == null;
        const target = self.owner;
        if (cancel) {
            self.owner = null;
            self.loss = cause;
        }
        if (ledger.fence == @as(*const anyopaque, @ptrCast(self))) ledger.revoke();
        if (cancel) {
            if (target) |watcher| watcher.cancel(watcher.context, cause);
        }
    }
}

pub fn pending(self: *const Fence) ?*Presentation {
    if (self.output_retiring) return null;
    const ledger = self.presentation orelse return null;
    const watcher = self.owner orelse return null;
    if (!self.blocked or self.loss != null or watcher.context != ledger.owner or ledger.fence != @as(*const anyopaque, @ptrCast(self)) or
        self.roster.seat == null or ledger.seat_epoch != self.roster.epoch) return null;
    return ledger;
}

// No installed caller. Only a still-valid owner can elect a clean exit.
// Loss is terminal, including reentrant loss during producer destruction
// or synchronous cancellation. The caller keeps storage alive until detach.
pub fn beginReplacement(self: *Fence, live: Lease.Live, clean: *Presentation.Replacement) !void {
    if (!self.validateLease(live)) return error.NoPrivateLease;
    const source = self.pending() orelse return error.NoPrivateLease;
    errdefer self.invalidateLease();
    try clean.freeze(source);
    errdefer clean.cancel();
    self.invalidateLease();
    if (self.retirement_lost or !self.output_retiring or self.loss != .output or
        self.owner != null or self.lease != null or self.presentation != null or
        self.roster.epoch != clean.ledger.seat_epoch) return error.RetirementLost;
    try clean.build();
    self.replacement = clean;
}

pub fn pendingReplacement(self: *const Fence) ?*Presentation {
    const clean = self.replacement orelse return null;
    if (!self.blocked or !self.output_retiring or self.retirement_lost or self.loss != .output or
        self.presentation != null or self.owner != null or self.lease != null or
        !clean.built or clean.ledger.failed or clean.ledger.fence != @as(*const anyopaque, @ptrCast(self)) or
        clean.ledger.owner != @as(*const anyopaque, @ptrCast(clean)) or self.roster.seat == null or
        self.roster.epoch != clean.ledger.seat_epoch) return null;
    return &clean.ledger;
}

pub fn outputBatch(self: *const Fence) ?*Presentation {
    if (self.replacement != null) return self.pendingReplacement();
    return self.pending();
}

pub fn observePresentation(self: *Fence, active: []const usize, head: Lease.Head, event: Presentation.Event) void {
    if (self.presentation == null) return;
    const ledger = self.pending() orelse return self.invalidateLease();
    if (!ledger.observe(active, head, event)) self.invalidateLease();
}

pub fn protectedReceipts(self: *const Fence) ?[]const Lease.Receipt {
    const ledger = self.pending() orelse return null;
    return ledger.complete();
}

pub fn validateLease(self: *Fence, live: Lease.Live) bool {
    const bound = if (self.lease) |*value| value else return false;
    if (self.blocked and self.loss == null) {
        if (self.owner) |watcher| {
            if (watcher.context == bound.owner and watcher.device == bound.registration.device and
                self.roster.current(live.registration, live.seat_name) and bound.matches(live)) {
                if (self.protectedReceipts()) |actual| {
                    const ledger = self.presentation orelse return false;
                    if (ledger.ticket.manager_generation != bound.ticket.manager_generation) {
                        self.invalidateLease();
                        return false;
                    }
                    // Both sets must independently match the frozen lease.
                    var observed = live;
                    observed.receipts = actual;
                    if (bound.matches(observed)) return true;
                }
            }
        }
    }
    self.invalidateLease();
    return false;
}

// One compositor-thread cancellation target per closed fence. No grant,
// key handling, renewal or capture release. Device identity only revokes.
pub const Cause = enum { lock, deactivate, focus, device, end, output };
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
    // Any roster change invalidates the previous neutral-seat check.
    self.invalidateLease();
    self.roster.remove(device);
    const target = self.owner orelse return;
    if (target.device == device) self.lose(.device);
}

pub fn lose(self: *Fence, cause: Cause) void {
    self.detach(cause);
    if (cause == .deactivate or cause == .end) self.roster.leave(cause == .end);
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
