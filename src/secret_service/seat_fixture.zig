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
    ime,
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

// Synthetic counterpart of Classic's early keyboard isolation point. No
// listener or callback grants a route. The host owns one stable instance
// until the observer and both output slots have retired.
const wlr = @import("wlroots");
const Fence = @import("../capture/prompt_fence.zig");
const Handoff = @import("authority_handoff_fixture.zig").Handoff;
const Exchange = @import("authority_process_fixture.zig").Exchange;
const Relay = @import("../session/secret_service_supervision.zig").Relay;

pub const Exclusive = struct {
    modal: Modal,
    fence: Fence = .{},
    ledger: Held = .{},
    binding: Binding = undefined,
    handoff: *Handoff,
    peer: *Exchange,
    relay: *Relay,
    batch: Batch = .{},
    topology: u64 = 1,
    modifiers: u32 = 0,

    const active_ids = [_]usize{ 11, 12 };
    const submitted = [_]Fence.Lease.Head{ .{ .id = 11, .commit = 31 }, .{ .id = 12, .commit = 42 } };

    pub fn deinit(self: *Exclusive) void {
        self.handoff.revoke();
        self.ledger.deinit(std.heap.page_allocator);
        self.modal.deinit();
    }

    fn cancel(raw: *anyopaque, _: Fence.Cause) void {
        const self: *Exclusive = @ptrCast(@alignCast(raw));
        self.handoff.revoke();
    }

    fn current(self: *Exclusive, published: anytype) bool {
        const source = self.binding.source;
        const challenge = self.handoff.gate.accepted orelse return false;
        const lease = self.handoff.checked(self.relay, published, challenge, source.device, source.generation) orelse return false;
        return self.handoff.modal == &self.modal and self.fence.blocked and self.fence.loss == null and
            self.topology == 1 and self.peer.manager == self.binding.ticket.manager_generation and
            self.peer.challenge.eql(challenge) and self.peer.live(self.relay) and
            self.handoff.gate.current(lease, self.relay.publication_generation);
    }

    // A fresh pair of real wlroots buffers for each independent trial.
    // The output IDs, dimensions, commit and present events remain synthetic.
    const Batch = struct {
        frames: [2]Fence.Presentation.Submission = .{ .{ .head = submitted[0] }, .{ .head = submitted[1] } },
        ledger: Fence.Presentation = undefined,

        fn attach(batch: *Batch, host: *Exclusive, target: *Fence) !void {
            if (target.presentation != null) return error.AlreadyAttached;
            batch.ledger = .{
                .owner = host,
                .ticket = host.binding.ticket,
                .fence = target,
                .seat_epoch = target.roster.epoch,
                .topology = host.topology,
                .submissions = &batch.frames,
            };
            errdefer batch.ledger.revoke();
            for (0..batch.frames.len) |i|
                try batch.ledger.constructHead(i, 64, 64);
            target.presentation = &batch.ledger;
        }

        fn commits(batch: *Batch, target: *Fence) !void {
            for (submitted) |head| {
                var state: wlr.Output.State = undefined;
                if (!batch.ledger.prepareOutput(&active_ids, head.id, head.commit - 1, 64, 64, &state))
                    return error.NoEmptyFrame;
                defer state.finish();
                target.observePresentation(&active_ids, head, .{ .commit = state.buffer });
            }
        }
    };

    // Stand-in addresses only. Never pass these identities into wlroots.
    // This tests one-shot synchronization metadata, not GPU completion.
    fn checkProducerSync() !void {
        var render: u8 = 0;
        var display: u8 = 0;
        const Sync = Fence.Presentation.ProducerSync;
        var state = wlr.Output.State.init();
        defer state.finish();
        var candidate = state;
        candidate.committed.wait_timeline = true;
        candidate.committed.signal_timeline = true;
        candidate.wait_timeline = &render;
        candidate.signal_timeline = &display;
        candidate.wait_point = 1;
        candidate.signal_point = 1;
        // Controlled kernel status values only. No sync_file or GPU is
        // constructed here. A display release without present earns nothing.
        var late = Sync{ .render = &render, .display = &display };
        if (late.ready(true, 1, 0) or !late.issue() or late.ready(true, 1, 0) or
            !late.observe(&candidate) or late.ready(false, 1, 0) or late.ready(true, 0, 0) or
            late.ready(true, 1, -5) or late.ready(true, -1, 0) or !late.ready(true, 1, 0))
            return error.UnverifiedCompletion;
        if (late.ready(true, 1, 1) or late.ready(false, 1, 1)) return error.ReleaseWasVisible;
        late.cancel();
        if (late.ready(true, 1, 0) or late.issue() or late.observe(&candidate)) return error.RevivedCompletion;
        var cancelled = Sync{ .render = &render, .display = &display };
        if (!cancelled.issue()) return error.NoProducer;
        cancelled.cancel();
        if (cancelled.observe(&candidate) or cancelled.ready(true, 1, 0)) return error.LateCompletion;
        var good = Sync{ .render = &render, .display = &display };
        if (!good.issue() or !good.observe(&candidate) or good.observe(&candidate) or good.issue())
            return error.ReusedProducer;
        for (0..6) |fault| {
            var wrong = candidate;
            switch (fault) {
                0 => wrong.wait_timeline = &display,
                1 => wrong.signal_timeline = &render,
                2 => wrong.wait_point = 0,
                3 => wrong.signal_point = 2,
                4 => wrong.committed.wait_timeline = false,
                else => wrong.committed.signal_timeline = false,
            }
            var sync = Sync{ .render = &render, .display = &display };
            if (!sync.issue() or sync.observe(&wrong) or sync.observe(&candidate) or sync.ready(true, 1, 0)) return error.InvalidProducerSync;
        }
    }

    // Never install this trial on the server. Exercise the same one-use
    // ledger with actual CPU buffer locks and simulated two-head feedback.
    fn checkReplacement(self: *Exclusive) !void {
        const Trial = enum { success, stale, wrong_buffer, discard, cancel, lock_pending };
        for (std.enums.values(Trial)) |fault| {
            var probe = self.fence;
            probe.presentation = null;
            probe.owner = null;
            var batch: Batch = .{};
            try batch.attach(self, &probe);
            defer probe.invalidateLease();
            batch.ledger.output_transaction = true;
            for (submitted) |head| {
                var state: wlr.Output.State = undefined;
                if (!batch.ledger.prepareOutput(&active_ids, head.id, head.commit - 1, 64, 64, &state))
                    return error.BadProtectedState;
                defer state.finish();
                if (!batch.ledger.takePrivate(&active_ids, head.id, head.commit - 1, 64, 64, &state) or
                    !batch.ledger.observe(&active_ids, head, .{ .commit = state.buffer }) or
                    !batch.ledger.observe(&active_ids, head, .{ .present = true })) return error.BadProtectedState;
            }
            const retained = (batch.ledger.buffer(1) orelse return error.NoEmptyFrame).lock();
            var held = true;
            defer if (held) retained.unlock();
            var clean: Fence.Presentation.Replacement = .{};
            try clean.freeze(&batch.ledger);
            defer clean.cancel();
            probe.invalidateLease();
            if (probe.ordinaryAllowed() or !clean.old[0].destroyed or clean.old[1].destroyed)
                return error.BadOldRelease;
            try clean.build();
            const fresh = &clean.ledger;
            for (submitted, 0..) |head, i| {
                const next = Fence.Lease.Head{ .id = head.id, .commit = head.commit + 1 };
                var state: wlr.Output.State = undefined;
                if (!fresh.prepareOutput(&active_ids, head.id, head.commit, 64, 64, &state))
                    return error.NoReplacement;
                defer state.finish();
                if (state.buffer == retained or fresh.takePrivate(&active_ids, head.id, head.commit - 1, 64, 64, &state) or
                    !fresh.takePrivate(&active_ids, head.id, head.commit, 64, 64, &state) or
                    fresh.takePrivate(&active_ids, head.id, head.commit, 64, 64, &state)) return error.ReusedReplacement;
                if (i == 1 and fault == .cancel) {
                    clean.cancel();
                    if (fresh.observe(&active_ids, next, .{ .commit = state.buffer })) return error.CancelledReplacement;
                    break;
                }
                if (i == 1 and fault == .wrong_buffer) {
                    if (fresh.observe(&active_ids, next, .{ .commit = retained })) return error.BadReplacementBuffer;
                    break;
                }
                if (!fresh.observe(&active_ids, next, .{ .commit = state.buffer }) or fresh.complete() != null)
                    return error.UnpresentedReplacement;
                if (i == 1 and fault == .lock_pending) {
                    // The first head presented. The second is committed and old storage is still held.
                    probe.replacement = &clean;
                    if (probe.pendingReplacement() != fresh) return error.NoPendingReplacement;
                    probe.lose(.lock);
                    if (!probe.retirement_lost or probe.replacement != null or probe.outputBatch() != null or
                        probe.ordinaryAllowed() or !probe.blocked or !fresh.failed or
                        fresh.observe(&active_ids, next, .{ .present = true })) return error.LockHandoffBypass;
                    break;
                }
                const accepted = fresh.observe(&active_ids, if (i == 1 and fault == .stale) head else next,
                    .{ .present = i == 0 or fault != .discard });
                if (accepted != (i == 0 or fault == .success)) return error.BadReplacementFeedback;
            }
            if (clean.replacedAndReleased()) return error.EarlyRetirement;
            held = false;
            retained.unlock();
            if (clean.replacedAndReleased() != (fault == .success) or probe.ordinaryAllowed() or !probe.blocked)
                return error.UnsafeReplacement;
        }
    }

    fn checkOwnership(self: *Exclusive) !void {
        try self.checkReplacement();
        try checkProducerSync();
        var probe = self.fence;
        probe.presentation = null;
        var trial: Batch = .{};
        try trial.attach(self, &probe);
        defer probe.invalidateLease();
        const base = trial.ledger.buffer(0) orelse return error.MissingBuffer;
        var data: *anyopaque = undefined;
        var format: u32 = 0;
        var stride: usize = 0;
        if (base.beginDataPtrAccess(wlr.Buffer.data_ptr_access_flag.write, &data, &format, &stride)) {
            base.endDataPtrAccess();
            return error.WritableEmptyFrame;
        }
        {
            if (!base.beginDataPtrAccess(wlr.Buffer.data_ptr_access_flag.read, &data, &format, &stride))
                return error.UnreadableEmptyFrame;
            defer base.endDataPtrAccess();
            const pixels: [*]const u32 = @ptrCast(@alignCast(data));
            if (format != 0x34325241 or stride != 256 or !std.mem.allEqual(u32, pixels[0 .. 64 * 64], 0xff000000))
                return error.NotEmpty;
        }
        const original = trial.ledger.binding(0);
        var wrong = original;
        wrong.ticket.manager_generation +%= 1;
        if (trial.frames[0].scene.buffer(wrong) != null) return error.StaleObserver;
        wrong = original;
        wrong.ticket.challenge.nonce[0] ^= 1;
        if (trial.frames[0].scene.buffer(wrong) != null) return error.StaleChallenge;
        wrong = original;
        wrong.seat_epoch +%= 1;
        if (trial.frames[0].scene.buffer(wrong) != null) return error.StaleSeat;
        wrong = original;
        wrong.topology +%= 1;
        if (trial.frames[0].scene.buffer(wrong) != null) return error.StaleTopology;
        var state: wlr.Output.State = undefined;
        if (trial.ledger.prepareOutput(&active_ids, 11, 31, 64, 64, &state) or
            trial.ledger.prepareOutput(&active_ids, 11, 30, 65, 64, &state)) return error.InvalidOutputAccepted;
        if (!trial.ledger.prepareOutput(&active_ids, 11, 30, 64, 64, &state)) return error.OutputRejected;
        defer state.finish();
        var duplicate: wlr.Output.State = undefined;
        if (state.buffer != base or trial.ledger.prepareOutput(&active_ids, 11, 30, 64, 64, &duplicate))
            return error.ReissuedOutput;
        // Isolate this cancellation from the enclosing live fixture owner.
        probe.owner = null;
        const Sink = struct {
            calls: usize = 0,

            pub fn commitState(sink: *@This(), _: *const wlr.Output.State) bool {
                sink.calls += 1;
                return true;
            }
        };
        var sink: Sink = .{};
        // Capture inhibition alone must not block an ordinary submission.
        var ordinary = wlr.Output.State.init();
        defer ordinary.finish();
        if (!probe.commitOrdinary(&sink, &ordinary)) return error.OrdinaryBlocked;
        trial.ledger.output_transaction = true;
        if (probe.commitOrdinary(&sink, &ordinary) or probe.commitOrdinary(&sink, &state))
            return error.OrdinaryBypass;
        if (trial.ledger.takePrivate(&active_ids, 11, 31, 64, 64, &state) or
            trial.ledger.takePrivate(&active_ids, 11, 30, 64, 64, &ordinary) or
            !trial.ledger.takePrivate(&active_ids, 11, 30, 64, 64, &state) or
            trial.ledger.takePrivate(&active_ids, 11, 30, 64, 64, &state)) return error.PrivateBypass;
        probe.invalidateLease();
        if (probe.commitOrdinary(&sink, &ordinary) or sink.calls != 1 or
            trial.ledger.takePrivate(&active_ids, 11, 30, 64, 64, &state)) return error.StaleSubmission;
        if (!probe.blocked or probe.loss != .output or probe.presentation != null) return error.UnfencedLoss;
        // The real output state still owns a lock. Its retained pointer
        // must no longer classify, even for the original challenge.
        if (!base.dropped or base.n_locks == 0 or trial.frames[0].scene.buffer(original) != null or
            trial.ledger.complete() != null) return error.StaleBuffer;
        if (trial.frames[0].scene.constructEmpty(original, 64, 64)) |_| return error.ReusedScene else |err| {
            if (err != error.InvalidEmptyScene) return err;
        }
    }

    fn startEmpty(self: *Exclusive) !void {
        if (self.modal.phase != .sealing or self.fence.presentation != null) return error.NotSealing;
        try self.checkOwnership();
        try self.batch.attach(self, &self.fence);
        const Ordinary = struct {
            fn destroy(base: *wlr.Buffer) callconv(.c) void {
                base.finish();
            }
            const impl = wlr.Buffer.Impl{
                .destroy = destroy,
                .get_dmabuf = null,
                .get_shm = null,
                .begin_data_ptr_access = null,
                .end_data_ptr_access = null,
            };
        };
        var ordinary: wlr.Buffer = undefined;
        ordinary.init(&Ordinary.impl, 64, 64);
        defer ordinary.drop();
        const FaultCase = enum { ordinary, wrong_owner, failed, early, stale, discarded, duplicate, duplicate_commit, missing, replaced, seat, invalidated };
        for (std.enums.values(FaultCase)) |fault| {
            var probe = self.fence;
            probe.presentation = null;
            var trial: Batch = .{};
            try trial.attach(self, &probe);
            defer probe.invalidateLease();
            const head = submitted[0];
            const commit = Fence.Presentation.Event{ .commit = trial.ledger.buffer(0) };
            switch (fault) {
                .ordinary => probe.observePresentation(&active_ids, head, .{ .commit = &ordinary }),
                .wrong_owner => probe.observePresentation(&active_ids, head, .{ .commit = self.batch.ledger.buffer(0) }),
                .failed => probe.observePresentation(&active_ids, head, .{ .commit = null }),
                .early => probe.observePresentation(&active_ids, head, .{ .present = true }),
                .missing => probe.observePresentation(active_ids[0..1], head, commit),
                .replaced => probe.observePresentation(&.{ 11, 13 }, head, commit),
                .seat => probe.leaveSeat(false),
                .invalidated => probe.invalidateLease(),
                else => {
                    probe.observePresentation(&active_ids, head, commit);
                    if (probe.presentation == null) return error.CommitRejected;
                    switch (fault) {
                        .stale => probe.observePresentation(&active_ids, .{ .id = 11, .commit = 30 }, .{ .present = true }),
                        .discarded => probe.observePresentation(&active_ids, head, .{ .present = false }),
                        .duplicate_commit => probe.observePresentation(&active_ids, head, commit),
                        .duplicate => {
                            probe.observePresentation(&active_ids, head, .{ .present = true });
                            probe.observePresentation(&active_ids, head, .{ .present = true });
                        },
                        else => unreachable,
                    }
                },
            }
            if (probe.presentation != null or probe.protectedReceipts() != null) return error.BadPresentationSurvived;
        }
        try self.batch.commits(&self.fence);
        for (submitted, 0..) |head, i| {
            if (!self.modal.trackProtected(self.binding.permit, @intCast(i), head.commit))
                return error.MissingReleaseTracking;
        }
        if (self.fence.protectedReceipts() != null) return error.CommitWithoutPresent;
        // Independent heads may complete in reverse order.
        self.fence.observePresentation(&active_ids, submitted[1], .{ .present = true });
    }

    fn evidence(self: *Exclusive, published: anytype) ?Fence.Lease.Live {
        const observer = self.binding.observer;
        if (observer.status != .observed or observer.observation == null)
            return null;
        const source = self.binding.source;
        const registration = self.fence.roster.lookup(source.device) orelse return null;
        if (registration.seat != @as(*const anyopaque, source.seat) or registration.generation != source.generation) return null;
        return .{
            .gate = &self.handoff.gate,
            .observer = &observer.observation.?,
            .manager = observer.generation,
            .selected = published.verifiedLease() orelse return null,
            .publication = self.relay.publication_generation,
            .seat_name = self.binding.source.seat.name,
            .registration = registration,
            .topology = self.topology,
            .receipts = self.fence.protectedReceipts() orelse return null,
        };
    }

    // Mutate isolated copies only. Rejection must empty each copy and a
    // later correct sample must not resurrect it.
    fn checkEvidence(self: *Exclusive, live: Fence.Lease.Live) !void {
        const FaultCase = enum { revoked, challenge, publication, observer, wrong_device, registration_epoch, seat, topology, missing, duplicate, stale, discarded, other_owner };
        for (std.enums.values(FaultCase)) |fault| {
            var probe = self.fence;
            probe.presentation = null;
            var trial: Batch = .{};
            try trial.attach(self, &probe);
            defer probe.invalidateLease();
            try trial.commits(&probe);
            for (submitted) |head| probe.observePresentation(&active_ids, head, .{ .present = true });
            if (!probe.validateLease(live)) return error.MissingBaselineReceipt;
            var sample = live;
            var gate = live.gate.*;
            var receipts = live.receipts[0..2].*;
            sample.receipts = &receipts;
            switch (fault) {
                .revoked => {
                    gate.revoke();
                    sample.gate = &gate;
                },
                .wrong_device => sample.registration.device = &probe,
                .challenge => receipts[0].challenge.nonce[0] ^= 1,
                .publication => sample.publication +%= 1,
                .observer => sample.manager +%= 1,
                .registration_epoch => sample.registration.generation +%= 1,
                .seat => sample.registration.seat_epoch +%= 1,
                .topology => sample.topology +%= 1,
                .missing => sample.receipts = receipts[0..1],
                .duplicate => receipts[1] = receipts[0],
                .stale => receipts[1].head.commit -%= 1,
                .discarded => receipts[1].presented = false,
                .other_owner => probe.owner.?.context = &probe,
            }
            if (probe.validateLease(sample) or probe.lease != null or probe.validateLease(live))
                return error.InvalidLeaseSurvived;
        }
        var roster_change = self.fence;
        roster_change.removed(&live);
        if (roster_change.lease != null or roster_change.roster.current(live.registration, live.seat_name))
            return error.RosterLeaseSurvived;
        var removed = self.fence;
        removed.owner = null; // Even if the cancellation watch has already detached.
        removed.removed(self.binding.source.device);
        if (removed.lease != null) return error.DetachedLeaseSurvived;
    }

    fn seal(self: *Exclusive, published: anytype) bool {
        if (self.modal.phase != .sealing or self.fence.lease != null) return false;
        if (!self.current(published) or self.ledger.any() or
            self.modifiers != 0 or self.ledger.down(self.binding.source.device, 45) != false) return false;
        const live = self.evidence(published) orelse return false;
        // The only population site. Preserve the submitted sequence
        // independently of the receipts observed through the presentation ledger.
        var snapshot: Fence.Lease = .{
            .owner = self,
            .ticket = self.binding.ticket,
            .registration = live.registration,
            .topology = self.topology,
            .count = submitted.len,
        };
        @memcpy(snapshot.heads[0..submitted.len], &submitted);
        self.fence.lease = snapshot;
        if (!self.fence.validateLease(live) or !self.modal.sealed(self.binding.permit, 1)) {
            self.fence.invalidateLease();
            return false;
        }
        return true;
    }

    const Delivery = enum { ordinary, blocked, typed, released };

    fn dispatch(self: *Exclusive, published: anytype, input: Ingress) Delivery {
        if (!self.fence.blocked) return .ordinary;
        if (!self.current(published) or self.modifiers != 0) {
            self.handoff.revoke();
            return .blocked;
        }
        const key = switch (input) {
            .direct => |key| key,
            else => return .blocked,
        };
        if (!self.binding.source.matches(key.device, key.generation)) {
            self.handoff.revoke();
            return .blocked;
        }
        // Drain held state during sealing. Neither a pre-seal press nor
        // its release can be replayed into the visible prompt.
        if (self.modal.phase == .sealing) {
            if (key.time_us > self.binding.last_us) {
                self.binding.last_us = key.time_us;
                self.ledger.observe(key.device, key.code, key.pressed);
            }
            return .blocked;
        }
        if (self.modal.phase != .visible) return .blocked;
        const live = self.evidence(published) orelse {
            self.handoff.revoke();
            return .blocked;
        };
        if (!self.fence.validateLease(live)) {
            self.handoff.revoke();
            return .blocked;
        }
        const edge = self.ledger.tapTransition(key.device, key.code, key.pressed);
        const typed = self.binding.route(input, .password);
        if (self.modal.phase != .visible) self.handoff.revoke();
        if (typed) return .typed;
        if (!key.pressed and edge and key.seat_key_count == 0 and self.ledger.down(key.device, key.code) == false)
            return .released;
        return .blocked;
    }

    fn press(self: *Exclusive) Ingress {
        const source = self.binding.source;
        return .{ .direct = .{ .device = source.device, .generation = source.generation, .time_us = 1001, .code = 45, .seat_key_count = 1, .pressed = true } };
    }

    pub fn exercise(self: *Exclusive, published: anytype) !void {
        const source = self.peer.admitted orelse return error.NoProcessRegistration;
        self.peer.admitted = null;
        const observer = (self.relay.watch orelse return error.NoWatch).observer;
        const ticket = (observer.observation orelse return error.NoObservation).ticket;
        if (self.handoff.modal != null or !self.fence.close() or
            !self.fence.watch(.{ .context = self, .cancel = cancel, .device = source.device })) return error.RouteAlreadyOwned;
        if (self.fence.lease != null) return error.UnexpectedLease;
        self.handoff.fence = &self.fence;
        self.handoff.modal = &self.modal;
        self.binding = .{ .source = source, .ticket = ticket, .observer = observer, .modal = &self.modal,
            .permit = undefined, .last_us = 1000, .ledger = &self.ledger };
        if (!self.current(published)) return error.UnverifiedRoute;
        try self.ledger.add(std.heap.page_allocator, source.device);
        const other: Device = .{ .seat = source.seat };
        try self.ledger.add(std.heap.page_allocator, &other);
        defer _ = self.ledger.remove(&other);
        self.modal.event(.desktop_confirmed_unlocked);
        const read = self.modal.acquire() orelse return error.NoBaselineRead;
        self.binding.permit = self.modal.begin(.normal_desktop, .{ .generation = ticket.challenge.serial, .mode = .setup }, 3, 0) orelse return error.NoModal;
        var event = self.press();
        try self.startEmpty();
        if (self.modal.publish(read) or self.seal(published)) return error.BadEmptyReceipt;
        if (self.dispatch(published, event) != .blocked) return error.EarlyDelivery;
        self.fence.observePresentation(&active_ids, submitted[0], .{ .present = true });
        if (self.fence.protectedReceipts() == null) return error.NoEmptyReceipts;
        if (self.seal(published)) return error.PrePromptHold;
        var up = event;
        up.direct.time_us += 1;
        up.direct.pressed = false;
        up.direct.seat_key_count = 0;
        if (self.dispatch(published, up) != .blocked or self.ledger.any()) return error.UndrainedPress;
        self.ledger.observe(&other, 45, true);
        if (self.seal(published)) return error.HeldKeyAdmitted;
        self.ledger.observe(&other, 45, false);
        self.modifiers = 1;
        if (self.seal(published)) return error.HeldModifierAdmitted;
        self.modifiers = 0;
        if (!self.seal(published) or self.seal(published)) return error.BadSeal;
        if (self.fence.ordinaryAllowed()) return error.LeasedOutputBypass;
        try self.checkEvidence(self.evidence(published) orelse return error.MissingLeaseEvidence);
        for ([_]Ingress{ .virtual_keyboard, .ipc, .ime, .nested, .repeat, .synthetic_release }) |input|
            if (self.dispatch(published, input) != .blocked) return error.ForeignDelivery;
        if (self.dispatch(published, event) != .blocked) return error.ReplayedBeforeSeal;
        event.direct.time_us += 2;
        if (self.dispatch(published, event) != .typed) return error.NoExclusivePress;
        event.direct.time_us += 1;
        if (self.dispatch(published, event) != .blocked) return error.RepeatDelivery;
        event.direct.time_us += 1;
        event.direct.pressed = false;
        event.direct.seat_key_count = 0;
        if (self.dispatch(published, event) != .released or self.ledger.any() or
            self.modal.password.len != 1 or self.modal.acquire() != null) return error.NoExclusiveRelease;
    }

    pub fn invalidate(self: *Exclusive, published: anytype, cause: enum { generation, child, topology }) !void {
        var event = self.press();
        event.direct.time_us = 1006;
        switch (cause) {
            .generation => event.direct.generation += 1,
            .child => try self.peer.finish(),
            .topology => self.topology += 1,
        }
        if (self.dispatch(published, event) != .blocked or !self.handoff.retired()) return error.StaleRoute;
    }

    pub fn checkRetired(self: *Exclusive, published: anytype, drain_first: bool) !void {
        if (self.fence.presentation != null or self.fence.lease != null or !self.handoff.retired() or self.modal.phase != .retiring or self.modal.guard.interactive or
            !std.mem.allEqual(u8, self.modal.password.bytes, 0) or !std.mem.allEqual(u8, self.modal.confirmation.bytes, 0) or
            self.dispatch(published, self.press()) != .blocked) return error.RouteSurvived;
        const permit = self.binding.permit;
        if (drain_first) self.modal.resourcesGone(permit);
        self.modal.released(permit, 0, 31);
        self.modal.released(permit, 1, 41);
        self.modal.replacement(permit, 0, 31);
        self.modal.presented(permit, 0, 31, true);
        if (self.modal.unreleased != 2 or self.modal.remaining != 3) return error.StaleReplacement;
        self.modal.replacement(permit, 0, 32);
        self.modal.presented(permit, 0, 32, true);
        self.modal.replacement(permit, 1, 43);
        self.modal.presented(permit, 1, 42, true);
        self.modal.presented(permit, 1, 43, false);
        if (self.modal.phase != .retiring or self.modal.remaining != 2) return error.EarlyClean;
        self.modal.replacement(permit, 1, 44);
        self.modal.presented(permit, 1, 44, true);
        if (self.modal.phase != .retiring or self.modal.remaining != 0) return error.EarlyRetirement;
        self.modal.released(permit, 1, 42);
        if (!drain_first) {
            if (self.modal.phase != .retiring) return error.Undrained;
            self.modal.resourcesGone(permit);
        }
        if (self.modal.phase != .idle or self.modal.acquire() != null or !self.fence.blocked) return error.UnsafeReopen;
    }
};
