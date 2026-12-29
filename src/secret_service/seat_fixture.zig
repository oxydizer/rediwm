//! Disposable only. No listener, host device access, key translation or grant.
const std = @import("std");
const devices = @import("../input/strict_dwt.zig");
const grant = @import("../session/authority_grant.zig");
const Observer = @import("../session/authority_observer.zig").Observer;
const Modal = @import("prompt_privacy.zig").Modal(.classic);
const Field = @import("local_prompt.zig").Controller.Field;

const identity = @import("seat_identity_fixture.zig");
const Seat = identity.Seat;
const Device = identity.Device;
const Registration = identity.Registration;

// Only direct dispatch can supply a device. Downstream sources have no
// device field and cannot be upgraded by matching a serial or key code.
const Ingress = union(enum) {
    direct: struct {
        device: *const Device,
        generation: u64,
        time_us: u64,
        seat_key_count: u32,
        pressed: bool,
        code: u32,
    },
    virtual_keyboard,
    ipc,
    nested,
    repeat,
    synthetic_release,
};

const Held = @import("../native_held_keys.zig").For(*const Device);

const Binding = struct {
    source: Registration,
    ticket: grant.Ticket,
    observer: *Observer,
    modal: *Modal,
    permit: Modal.Permit,
    last_us: u64,
    held: devices.Keyboard = .{},
    ledger: *Held,

    fn current(self: *const Binding) bool {
        const obs = if (self.observer.observation) |*value| value else return false;
        const challenge = self.observer.challenge orelse return false;
        const lease = self.observer.lease orelse return false;
        return self.ticket.challenge.valid() and challenge.eql(self.ticket.challenge) and
            self.observer.status == .observed and !obs.input_confirmed and
            obs.tracks(self.ticket, lease, challenge.publication_generation, self.observer.generation, self.source.seat.name) and
            self.modal.phase == .visible and self.permit.owner == self.modal and
            self.permit.generation == self.modal.guard.generation and
            self.modal.worker.generation == self.ticket.challenge.serial;
    }

    fn retire(self: *Binding) void {
        self.held = .{};
        self.modal.event(.compositor_lost);
    }

    fn route(self: *Binding, event: Ingress, field: Field) bool {
        if (!self.current()) {
            self.retire();
            return false;
        }
        const key = switch (event) {
            .direct => |key| key,
            else => return false,
        };
        if (!self.source.matches(key.device, key.generation)) {
            self.retire();
            return false;
        }
        if (key.time_us <= self.last_us or !devices.typingKey(key.code)) return false;
        self.last_us = key.time_us;
        const down = self.held.held.isSet(key.code);
        // Consult Clint's seat-wide ledger before its observe step. A
        // prompt-local tracker starts empty and cannot attest enrollment,
        // preexisting holds or another keyboard's simultaneous press.
        // Only isolated synthetic presses are in scope for this fixture.
        const prior = self.ledger.down(key.device, key.code) orelse {
            self.retire();
            return false;
        };
        const edge = self.ledger.tapTransition(key.device, key.code, key.pressed);
        self.ledger.observe(key.device, key.code, key.pressed);
        if (prior != down or (key.pressed and !down and !edge)) {
            self.retire();
            return false;
        }
        self.held.observe(key.code, key.pressed, key.time_us);
        if (!key.pressed or down or key.seat_key_count != 1) return false;
        // Fixed synthetic scalar only. No host keymap or input bytes.
        return self.modal.key(self.permit, .physical_seat, field, "x", 2);
    }
};

pub fn begin(observer: *Observer, modal: *Modal, loss: Observer.Loss) !Modal.Permit {
    // No modal, even the empty sealing phase, for another login seat.
    const obs = if (observer.observation) |*value| value else return error.WrongLoginSeat;
    const lease = observer.lease orelse return error.WrongLoginSeat;
    const challenge = observer.challenge orelse return error.WrongLoginSeat;
    const ticket = obs.ticket;
    if (observer.status != .observed or obs.input_confirmed or !challenge.eql(ticket.challenge) or
        !obs.tracks(ticket, lease, challenge.publication_generation, observer.generation, identity.seat_name))
        return error.WrongLoginSeat;
    var wrong = ticket;
    wrong.challenge.nonce[0] ^= 1;
    if (observer.watchLoss(wrong, loss) or !observer.watchLoss(ticket, loss) or
        observer.watchLoss(ticket, loss)) return error.WrongLossBinding;
    const worker = @import("local_prompt.zig").Ticket{ .generation = ticket.challenge.serial, .mode = .setup };
    if (modal.begin(.normal_desktop, worker, 3, 0) != null) return error.ObservationAuthorizedPrompt;
    modal.event(.desktop_confirmed_unlocked);
    const pending = modal.acquire() orelse return error.NoPrePromptRead;
    const permit = modal.begin(.normal_desktop, worker, 3, 0) orelse return error.NoPrompt;
    if (modal.publish(pending) or modal.acquire() != null) return error.ReadSurvivedSeal;
    return permit;
}

pub fn exercise(observer: *Observer, modal: *Modal, permit: Modal.Permit, fault: ?Fault) !void {
    return sequence(observer, modal, permit, fault, 1);
}

pub fn maskSequence(observer: *Observer, modal: *Modal, permit: Modal.Permit) !void {
    return sequence(observer, modal, permit, null, 4);
}

fn sequence(observer: *Observer, modal: *Modal, permit: Modal.Permit, fault: ?Fault, count: usize) !void {
    var seat: Seat = .{ .id = 1 };
    const other: Seat = .{ .id = 2 };
    var device: Device = .{ .seat = &seat };
    const foreign: Device = .{ .seat = &seat };
    var ledger: Held = .{};
    defer ledger.deinit(std.heap.page_allocator);
    try ledger.add(std.heap.page_allocator, &device);
    try ledger.add(std.heap.page_allocator, &foreign);
    var binding: Binding = .{
        .ledger = &ledger,
        .source = .{ .seat = &seat, .device = &device, .generation = 2 },
        .ticket = observer.observation.?.ticket,
        .observer = observer,
        .modal = modal,
        .permit = permit,
        .last_us = 1000,
    };
    defer binding.held = .{};
    for ([_]Ingress{ .virtual_keyboard, .ipc, .nested, .repeat, .synthetic_release }) |input|
        if (binding.route(input, .password)) return error.ForeignIngress;
    var event: Ingress = .{ .direct = .{ .device = &device, .generation = 2, .time_us = 1000, .seat_key_count = 1, .pressed = true, .code = 45 } };
    if (binding.route(event, .password)) return error.QueuedBeforeSeal;
    event.direct.time_us += 1;
    if (!binding.route(event, .password)) return error.MissingPress;
    event.direct.time_us += 1;
    if (binding.route(event, .password)) return error.RepeatedPress;
    event.direct.pressed = false;
    event.direct.seat_key_count = 0;
    event.direct.time_us += 1;
    if (binding.route(event, .password)) return error.ReleaseTyped;
    event.direct.pressed = true;
    event.direct.seat_key_count = 1;
    event.direct.time_us += 1;
    // A seat-wide duplicate still updates the device held state, so a
    // following repeat cannot be mistaken for the original down edge.
    event.direct.seat_key_count = 2;
    if (binding.route(event, .password)) return error.DuplicateSeatPress;
    event.direct.time_us += 1;
    event.direct.seat_key_count = 1;
    if (binding.route(event, .password)) return error.RepeatedSeatPress;
    event.direct.time_us += 1;
    event.direct.pressed = false;
    event.direct.seat_key_count = 0;
    if (binding.route(event, .password)) return error.ReleaseTyped;
    event.direct.time_us += 1;
    event.direct.seat_key_count = 1;
    event.direct.pressed = true;
    for (1..count) |_| {
        if (!binding.route(event, .password)) return error.MissingPress;
        event.direct = .{ .device = &device, .generation = 2, .code = 45, .time_us = event.direct.time_us + 1, .pressed = false, .seat_key_count = 0 };
        if (binding.route(event, .password)) return error.ReleaseTyped;
        event.direct.pressed = true;
        event.direct.seat_key_count = 1;
        event.direct.time_us += 1;
    }
    if (fault) |loss| {
        switch (loss) {
            .unenrolled => _ = ledger.remove(&device),
            .already_held => ledger.observe(&device, event.direct.code, true),
            .foreign_held => ledger.observe(&foreign, event.direct.code, true),
            .replug => event.direct.generation -= 1,
            .other_device => event.direct.device = &foreign,
            .seat_change => device.seat = &other,
            .deactivated => seat.active = false,
            .foreign_seat => seat.name = "seat1",
            .virtual => device.path = "/sys/devices/virtual/input/input0/event0",
            .unknown => device.path = null,
            .tag_lost => device.keyboard = false,
            .challenge => binding.ticket.challenge.nonce[0] ^= 1,
            .owner => binding.ticket.manager_generation += 1,
            .focus => binding.retire(),
            .unplug => {
                binding.retire();
                if (modal.phase != .retiring or modal.password.len != 0) return error.DeferredRetirement;
                event.direct.generation += 1;
            },
        }
        if (binding.route(event, .confirmation) or modal.phase != .retiring or
            !std.mem.allEqual(u8, modal.password.bytes, 0) or !std.mem.allEqual(u8, modal.confirmation.bytes, 0) or
            modal.acquire() != null or binding.route(event, .password)) return error.SourceSurvivedLoss;
    } else {
        if (!binding.route(event, .confirmation)) return error.MissingConfirmation;
        event.direct.time_us += 1;
        event.direct.pressed = false;
        event.direct.seat_key_count = 0;
        if (binding.route(event, .confirmation) or ledger.any()) return error.HeldAfterSequence;
    }
}

pub const Fault = enum { replug, other_device, seat_change, deactivated, foreign_seat, virtual, unknown, tag_lost, challenge, owner, focus, unplug, unenrolled, already_held, foreign_held };
