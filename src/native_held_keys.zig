//! Which keys are physically down, on which keyboard. The seat only knows the
//! ones a client was told about: shortcuts, the lock and input methods consume
//! theirs. A keymap must not change under any of them.
const std = @import("std");

/// `Device` identifies a keyboard while it is plugged in.
pub fn For(comptime Device: type) type {
    return struct {
        const Self = @This();
        pub const Codes = std.StaticBitSet(0x300); // up to KEY_MAX
        const Keyboards = std.AutoHashMapUnmanaged(Device, Codes);

        // One pinned owner per direct Input, serialized on the compositor
        // thread. Sessions are never recycled within this device type.
        var last_session: u64 = 0;
        pub const Ticket = struct { session: u64, epoch: u64 };

        keyboards: Keyboards = .empty,
        roster: u64 = 0,

        pin: ?*Self = null,
        session: u64 = 0,
        epoch: u64 = 0,
        modal: ?Modal = null,

        pub fn bind(self: *Self) void {
            if (self.pin != null or last_session == ~@as(u64, 0)) return;
            last_session += 1;
            self.pin = self;
            self.session = last_session;
        }

        /// Dormant. The installed compositor never requests this ticket.
        pub fn beginModal(self: *Self, modifiers: bool) ?Ticket {
            if (self.pin != self or self.session == 0 or self.modal != null or self.epoch == ~@as(u64, 0)) return null;
            var policy = Modal.init(self, self.session);
            if (!policy.begin(self.epoch + 1, modifiers)) return null;
            self.epoch += 1;
            self.modal = policy;
            return .{ .session = self.session, .epoch = self.epoch };
        }

        fn matches(self: *Self, ticket: Ticket) bool {
            return self.pin == self and self.session != 0 and self.modal != null and
                ticket.session == self.session and ticket.epoch == self.epoch;
        }

        pub fn retireModal(self: *Self, ticket: Ticket) bool {
            return self.matches(ticket) and self.modal.?.retire(ticket.epoch);
        }

        pub fn finishModal(self: *Self, ticket: Ticket, modifiers: bool) bool {
            if (!self.matches(ticket) or !self.modal.?.drained(modifiers)) return false;
            self.modal = null;
            return true;
        }

        // Null alone permits ordinary pre-aggregate processing. A lost
        // owner continues excluding input through teardown. No key delivery.
        pub fn modalEdge(self: *Self, device: Device, code: u32, pressed: bool, verified: bool) ?Modal.Decision {
            const policy = if (self.modal) |*active| active else return null;
            if (self.pin != self or self.session == 0 or !verified) {
                self.sessionLost();
                return .reject;
            }
            const decision = policy.edge(self.epoch, device, code, pressed, .{ .physical = .{ .session = self.session, .roster = self.roster } });
            if (decision == .reject) self.sessionLost();
            return decision;
        }

        // May run again from close_restricted after the map has gone.
        pub fn sessionLost(self: *Self) void {
            self.session = 0;
            if (self.modal) |*policy| policy.sessionLost();
        }

        pub fn topologyChanged(self: *Self) void {
            if (self.modal != null) self.sessionLost();
        }

        pub fn add(self: *Self, a: std.mem.Allocator, device: Device) !void {
            self.topologyChanged();
            self.roster +|= 1;
            try self.keyboards.put(a, device, .empty);
        }

        pub fn observe(self: *Self, device: Device, code: u32, pressed: bool) void {
            const codes = self.keyboards.getPtr(device) orelse return;
            if (code < Codes.bit_length) codes.setValue(code, pressed);
        }

        /// The keyboard is gone. Returns the keys only it still held.
        pub fn remove(self: *Self, device: Device) Codes {
            self.topologyChanged();
            self.roster +|= 1;
            var alone = (self.keyboards.fetchRemove(device) orelse return .empty).value;
            var others = self.keyboards.valueIterator();
            while (others.next()) |codes| alone.setIntersection(codes.complement());
            return alone;
        }

        /// Null means the device/code was never enrolled.
        pub fn down(self: *const Self, device: Device, code: u32) ?bool {
            const keys = self.keyboards.get(device) orelse return null;
            if (code >= Codes.bit_length) return null;
            return keys.isSet(code);
        }

        /// Admit a tap candidate only from an enrolled device and a genuine
        /// transition. A press with another physical key held cannot begin it.
        pub fn tapTransition(self: *const Self, device: Device, code: u32, pressed: bool) bool {
            const was_down = self.down(device, code) orelse return false;
            return was_down != pressed and (!pressed or !self.any());
        }

        /// One update per libinput edge, before seat-wide duplicate collapse.
        /// The result is the lone-tap decision, never device authentication.
        pub inline fn observePhysical(self: *Self, device: Device, code: u32, pressed: bool) bool {
            const tap = self.tapTransition(device, code, pressed);
            self.observe(device, code, pressed);
            return tap;
        }

        pub fn any(self: *const Self) bool {
            var all = self.keyboards.valueIterator();
            while (all.next()) |codes| if (codes.findFirstSet() != null) return true;
            return false;
        }

        /// Borrow one pinned Held instance for one session. A roster change
        /// invalidates every registration, including reuse of the same address.
        /// The owner must call sessionLost before VT loss or destroying Held.
        pub const Modal = struct {
            pub const Lifetime = struct { session: u64, roster: u64 };
            pub const Source = union(enum) { physical: Lifetime, virtual, injected, repeat };
            pub const Decision = enum { reject, swallow, press };
            held: *Self,
            lifetime: Lifetime,
            epoch: u64 = 0,
            phase: enum { idle, modal, draining, lost } = .idle,

            pub fn init(held: *Self, session: u64) Modal {
                return .{ .held = held, .lifetime = .{ .session = session, .roster = held.roster } };
            }

            fn live(self: *Modal) bool {
                if (self.phase == .lost) return false;
                if (self.lifetime.session == 0 or self.lifetime.roster == ~@as(u64, 0) or
                    self.held.roster != self.lifetime.roster) self.sessionLost();
                return self.phase != .lost;
            }

            pub fn sessionLost(self: *Modal) void {
                self.phase = .lost;
            }

            pub fn begin(self: *Modal, epoch: u64, modifiers: bool) bool {
                if (!self.live() or self.phase != .idle or epoch <= self.epoch or modifiers or
                    self.held.keyboards.count() == 0 or self.held.any()) return false;
                self.epoch = epoch;
                self.phase = .modal;
                return true;
            }

            pub fn retire(self: *Modal, epoch: u64) bool {
                if (!self.live() or self.phase != .modal or epoch != self.epoch) return false;
                self.phase = .draining;
                return true;
            }

            pub fn drained(self: *Modal, modifiers: bool) bool {
                if (!self.live() or self.phase != .draining or modifiers or self.held.any()) return false;
                self.phase = .idle;
                return true;
            }

            /// Replaces observePhysical for this edge. The caller classifies
            /// provenance before aggregation. A token alone proves no hardware.
            pub fn edge(self: *Modal, epoch: u64, device: Device, code: u32, pressed: bool, source: Source) Decision {
                if (!self.live() or source != .physical) return .reject;
                if (epoch != self.epoch or source.physical.session != self.lifetime.session or
                    source.physical.roster != self.lifetime.roster or
                    (self.phase != .modal and self.phase != .draining))
                {
                    self.sessionLost();
                    return .reject;
                }
                const down_before = self.held.down(device, code) orelse {
                    self.sessionLost();
                    return .reject;
                };
                // A second owner of the same key is ambiguous. Record both
                // so neither release alone can reopen ordinary delivery.
                if (!pressed and !down_before) {
                    self.sessionLost();
                    return .reject;
                }
                if (pressed) {
                    var devices = self.held.keyboards.valueIterator();
                    while (devices.next()) |codes| if (codes.isSet(code)) {
                        _ = self.retire(epoch);
                        break;
                    };
                }
                _ = self.held.observePhysical(device, code, pressed);
                return if (pressed and self.phase == .modal) .press else .swallow;
            }
        };

        pub fn deinit(self: *Self, a: std.mem.Allocator) void {
            self.sessionLost();
            self.roster = ~@as(u64, 0);
            self.keyboards.deinit(a);
        }
    };
}

test "native held keys end with the last keyboard that holds one" {
    const t = std.testing;
    var held: For(u8) = .{};
    defer held.deinit(t.allocator);
    try held.add(t.allocator, 1);
    try held.add(t.allocator, 2);
    try t.expect(!held.any());
    // The same key on both: libinput reports the seat one press and one release.
    held.observe(1, 30, true);
    held.observe(2, 30, true);
    held.observe(1, 30, false);
    try t.expect(held.any());
    held.observe(2, 30, false);
    try t.expect(!held.any());
    // Unplugged with keys down: a key the other one also holds stays down.
    held.observe(1, 30, true);
    held.observe(1, 125, true);
    held.observe(2, 125, true);
    const alone = held.remove(1);
    try t.expect(alone.isSet(30) and !alone.isSet(125) and held.any());
    try t.expect(held.remove(2).isSet(125) and !held.any());
    // Unknown keyboards and codes are ignored, not stored.
    held.observe(1, 30, true);
    try held.add(t.allocator, 1);
    held.observe(1, 0x300, true);
    try t.expect(!held.any() and held.remove(9).findFirstSet() == null);
}

test "native held keys lone Super gesture rejects duplicate and other keyboards" {
    const t = std.testing;
    var held: For(u8) = .{};
    defer held.deinit(t.allocator);
    try held.add(t.allocator, 1);
    try held.add(t.allocator, 2);
    try t.expect(!held.tapTransition(3, 125, true));
    try t.expect(held.tapTransition(1, 125, true));
    held.observe(1, 125, true);
    try t.expect(!held.tapTransition(1, 125, true));
    try t.expect(!held.tapTransition(2, 125, true));
    try t.expect(!held.tapTransition(2, 126, true));
    try t.expect(!held.tapTransition(2, 125, false));
    held.observe(2, 125, true);
    try t.expect(held.tapTransition(1, 125, false));
    held.observe(1, 125, false);
    try t.expect(held.any());
    _ = held.remove(2);
    try t.expect(!held.any() and !held.tapTransition(2, 125, false));
    try t.expect(held.tapTransition(1, 126, true));
}

test "native held keys consumed console chord still fences lone Super until final aggregate release" {
    const t = std.testing;
    var held: For(u8) = .{};
    defer held.deinit(t.allocator);
    try held.add(t.allocator, 1);
    try held.add(t.allocator, 2);
    // The console handler keeps F3 out of the client/gesture ledger. The
    // direct input physical ledger sees it before that decision, though.
    held.observe(1, 29, true); // Ctrl
    held.observe(1, 56, true); // Alt
    held.observe(1, 61, true); // consumed F3
    held.observe(1, 56, false);
    held.observe(1, 29, false);
    try t.expect(!held.tapTransition(2, 125, true));
    held.observe(2, 125, true);
    held.observe(2, 125, false);
    // The duplicate F3 must not end the consumed aggregate pair when one
    // keyboard disappears. Only the last physical owner produces its up.
    try t.expect(!held.tapTransition(2, 61, true));
    held.observe(2, 61, true);
    const first = held.remove(1);
    try t.expect(!first.isSet(61) and held.any());
    try t.expect(!held.tapTransition(2, 125, true));
    const last = held.remove(2);
    try t.expect(last.isSet(61) and !held.any());
    try held.add(t.allocator, 2);
    try t.expect(held.tapTransition(2, 125, true));
}

test "modal pre-aggregate keyboard replay quarantines held input and drains only physical owners" {
    const t = std.testing;
    const Held = For(u8);
    var held: Held = .{};
    defer held.deinit(t.allocator);
    try held.add(t.allocator, 1);
    try held.add(t.allocator, 2);
    var replay = Held.Modal.init(&held, 11);
    const physical: Held.Modal.Source = .{ .physical = replay.lifetime };
    held.observe(1, 28, true); // Return before takeover
    try t.expect(!replay.begin(1, false));
    held.observe(1, 28, false);
    try t.expect(!replay.begin(1, true)); // depressed or latched modifier
    try t.expect(replay.begin(1, false));
    try t.expect(replay.edge(1, 1, 30, true, .injected) == .reject);
    try t.expect(replay.edge(1, 1, 30, true, physical) == .press);
    try t.expect(replay.edge(1, 1, 30, true, .repeat) == .reject);
    try t.expect(replay.edge(1, 2, 30, true, physical) == .swallow);
    try t.expect(replay.edge(1, 1, 30, false, physical) == .swallow);
    try t.expect(replay.edge(1, 2, 30, false, .virtual) == .reject);
    try t.expect(!replay.drained(false));
    try t.expect(replay.edge(1, 2, 30, false, physical) == .swallow);
    try t.expect(!replay.drained(true) and replay.drained(false));
    try t.expect(replay.begin(2, false));
    try t.expect(replay.edge(2, 1, 31, true, physical) == .press);
    try t.expect(!replay.retire(1) and replay.retire(2));
    try t.expect(replay.edge(2, 1, 31, false, .injected) == .reject);
    try t.expect(!replay.drained(false));
    try t.expect(replay.edge(2, 1, 31, false, physical) == .swallow);
    try t.expect(replay.drained(false));
    try t.expect(replay.begin(3, false));
    try t.expect(replay.edge(3, 1, 31, true, physical) == .press);
    try t.expect(replay.edge(3, 1, 31, true, physical) == .swallow);
    try t.expect(replay.edge(3, 1, 31, false, physical) == .swallow);
    try t.expect(replay.drained(false) and !replay.begin(3, false));
    try t.expect(replay.begin(4, false));
    _ = held.remove(1);
    try held.add(t.allocator, 1); // same address, new lifetime
    try t.expect(replay.edge(4, 1, 31, true, physical) == .reject);
    try t.expect(!replay.drained(false) and !replay.begin(5, false));
    var stale = Held.Modal.init(&held, 11);
    try t.expect(stale.begin(5, false));
    try t.expect(stale.edge(5, 1, 30, true, physical) == .reject); // old registration
    const fresh: Held.Modal.Source = .{ .physical = stale.lifetime };
    var foreign = Held.Modal.init(&held, 11);
    try t.expect(foreign.begin(6, false));
    try t.expect(foreign.edge(6, 3, 30, true, fresh) == .reject);
    try t.expect(foreign.edge(6, 1, 30, true, fresh) == .reject);
    var unmatched = Held.Modal.init(&held, 11);
    try t.expect(unmatched.begin(7, false));
    try t.expect(unmatched.edge(7, 1, 30, false, fresh) == .reject and !unmatched.retire(7));
    var next = Held.Modal.init(&held, 12);
    try t.expect(next.begin(7, false));
    try t.expect(next.edge(7, 1, 42, true, fresh) == .reject); // old session
    var vt = Held.Modal.init(&held, 12);
    try t.expect(vt.begin(8, false));
    const current: Held.Modal.Source = .{ .physical = vt.lifetime };
    try t.expect(vt.edge(8, 1, 42, true, current) == .press);
    vt.sessionLost();
    try t.expect(vt.edge(8, 1, 42, false, current) == .reject);
    try t.expect(!vt.drained(false) and !vt.begin(9, false) and held.any());
}

test "pinned modal owner binds pre-aggregate decisions to one input lifetime" {
    const t = std.testing;
    const Held = For(u8);
    var first: Held = .{};
    defer first.deinit(t.allocator);
    first.bind();
    try first.add(t.allocator, 1);
    try t.expect(first.modalEdge(1, 30, true, true) == null and !first.any());
    const ticket = first.beginModal(false) orelse return error.NoTicket;
    try t.expect(first.beginModal(false) == null);
    try t.expect(first.modalEdge(1, 30, true, true).? == .press);
    try t.expect(first.retireModal(ticket) and !first.finishModal(ticket, false));
    try t.expect(first.modalEdge(1, 30, false, true).? == .swallow);
    try t.expect(first.finishModal(ticket, false));
    const second = first.beginModal(false) orelse return error.NoTicket;
    try t.expect(second.epoch > ticket.epoch and !first.retireModal(ticket));
    try first.add(t.allocator, 1); // duplicate registration cancels before mutation
    try t.expect(!first.retireModal(second) and first.modalEdge(1, 30, true, true).? == .reject);

    var replacement: Held = .{};
    defer replacement.deinit(t.allocator);
    replacement.bind();
    try replacement.add(t.allocator, 1);
    const fresh = replacement.beginModal(false) orelse return error.NoTicket;
    try t.expect(fresh.session != ticket.session and !replacement.retireModal(ticket));
    _ = replacement.remove(1);
    try replacement.add(t.allocator, 1);
    try t.expect(!replacement.retireModal(fresh) and replacement.beginModal(false) == null);

    var vt: Held = .{};
    defer vt.deinit(t.allocator);
    vt.bind();
    try vt.add(t.allocator, 2);
    const active = vt.beginModal(false) orelse return error.NoTicket;
    vt.sessionLost(); // also called before deferred KMS overlay teardown
    vt.sessionLost();
    vt.bind();
    try t.expect(!vt.retireModal(active) and vt.beginModal(false) == null);
    try t.expect(vt.modalEdge(2, 31, true, true).? == .reject);

    var foreign: Held = .{};
    defer foreign.deinit(t.allocator);
    foreign.bind();
    try foreign.add(t.allocator, 3);
    try t.expect(foreign.beginModal(false) != null);
    try t.expect(foreign.modalEdge(3, 30, true, false).? == .reject and !foreign.any());
    try t.expect(foreign.modalEdge(3, 30, true, true).? == .reject);
}
