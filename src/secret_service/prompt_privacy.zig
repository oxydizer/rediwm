//! Test-only joint model of protected presentation and a private input helper.
//! Keep one stable instance per session until all callbacks have drained.
//! See docs/plans/secret-prompt-privacy.md for the required backend proofs.
const std = @import("std");
const local = @import("local_prompt.zig");
const session = @import("session_guard.zig");
const channel = @import("prompt_channel.zig");
const mask = @import("prompt_mask.zig");
const Session = @import("startup_gate.zig").Session;

pub const Backend = enum { classic, clint };
pub const Source = enum { physical_seat, virtual_keyboard, automation, ime, clipboard, other_seat };
pub const View = struct { mode: local.Mode, password: []const u8, confirmation: ?[]const u8 };

/// Bits are stable slots in the host's frozen output snapshot, never a live
/// list index. Reject an unrepresentable topology before requesting a prompt.
pub fn Modal(comptime backend: Backend) type {
    return struct {
        const Self = @This();
        const Serial = switch (backend) {
            .classic => u32, // wlr_output.commit_seq may wrap to zero
            .clint => u64, // nonzero presentation ticket
        };
        const Phase = enum { idle, sealing, visible, retiring };
        pub const Permit = struct { owner: *const Self, generation: u64 };
        pub const Read = struct { owner: *const Self, epoch: u64 };

        guard: session.Guard = .{},
        read_epoch: u64 = 0,
        phase: Phase = .idle,
        worker: local.Ticket = .{ .mode = .unlock, .generation = 0 },
        password: local.Input,
        confirmation: local.Input,
        started: u64 = 0,
        last: u64 = 0,
        remaining: u64 = 0,
        clean: [64]?Serial = @splat(null),
        drained: bool = false,
        // Test-only Classic producer callbacks, independent of clean flips.
        protected_serial: [64]?Serial = @splat(null),
        unreleased: u64 = 0,

        pub fn init() !Self {
            var password = try local.Input.init();
            errdefer password.deinit();
            return .{ .password = password, .confirmation = try local.Input.init() };
        }

        /// Only after the host has stopped all producers and callbacks.
        pub fn deinit(self: *Self) void {
            self.password.deinit();
            self.confirmation.deinit();
            self.* = undefined;
        }

        /// Synchronous notification from the trusted session owner. Resume
        /// never restores a prior prompt or releases the retirement fence.
        pub fn event(self: *Self, change: session.Event) void {
            if (self.guard.event(change) != .none) {
                self.read_epoch +|= 1;
                self.revoke();
            }
        }

        /// Called only on a trusted local action with a ticket received from
        /// the private worker. The ticket by itself grants no authority.
        pub fn begin(self: *Self, kind: Session, ticket: local.Ticket, outputs: u64, now: u64) ?Permit {
            if (kind != .normal_desktop or outputs == 0 or self.phase != .idle or
                ticket.generation <= self.worker.generation) return null;
            const grant = self.guard.beginPrompt() orelse return null;
            self.read_epoch +|= 1;
            self.phase = .sealing;
            self.worker = ticket;
            self.remaining = outputs;
            self.protected_serial = @splat(null);
            self.unreleased = 0;
            self.started = now;
            self.last = now;
            self.drained = false;
            return .{ .owner = self, .generation = grant.generation };
        }

        fn matches(self: *const Self, permit: Permit) bool {
            return permit.owner == self and permit.generation == self.guard.generation;
        }

        /// Check before acquiring any pixels or inspection data, and again
        /// at publication. An old asynchronous result can never become valid.
        pub fn acquire(self: *const Self) ?Read {
            if (self.phase != .idle or !self.guard.interactive or self.guard.ended or self.read_epoch == std.math.maxInt(u64)) return null;
            return .{ .owner = self, .epoch = self.read_epoch };
        }

        pub fn publish(self: *const Self, read: Read) bool {
            return read.owner == self and self.acquire() != null and read.epoch == self.read_epoch;
        }

        /// The host must cancel old readers, establish exclusive seat focus
        /// and inhibit all new exports before acknowledging this transition.
        pub fn sealed(self: *Self, permit: Permit, now: u64) bool {
            if (!self.matches(permit)) return false;
            self.expire(now);
            if (self.phase != .sealing) return false;
            self.phase = .visible;
            return true;
        }

        /// Arm one host deadline. Check the same clock on every entry too.
        pub fn expire(self: *Self, now: u64) void {
            if (now < self.last or now - self.started >= local.lifetime_ms) self.revoke() else self.last = now;
        }

        pub fn view(self: *Self, permit: Permit, now: u64) ?View {
            if (!self.matches(permit)) return null;
            self.expire(now);
            if (self.phase != .visible) return null;
            return .{
                .mode = self.worker.mode,
                .password = mask.text(std.unicode.utf8CountCodepoints(self.password.value()) catch unreachable),
                .confirmation = if (self.worker.mode == .setup)
                    mask.text(std.unicode.utf8CountCodepoints(self.confirmation.value()) catch unreachable)
                else
                    null,
            };
        }

        /// The seat owner supplies exactly one translated printable scalar.
        /// No text protocol, paste, reveal or generic widget dispatcher.
        pub fn key(self: *Self, permit: Permit, source: Source, field: local.Controller.Field, bytes: []const u8, now: u64) bool {
            if (!self.matches(permit) or source != .physical_seat) return false;
            self.expire(now);
            if (self.phase != .visible) return false;
            if (field == .confirmation and self.worker.mode != .setup) return false;
            if (bytes.len == 0 or bytes.len > 4 or !std.unicode.utf8ValidateSlice(bytes) or
                (std.unicode.utf8CountCodepoints(bytes) catch return false) != 1) return false;
            const scalar = std.unicode.utf8Decode(bytes) catch return false;
            if (scalar < 0x20 or (scalar >= 0x7f and scalar <= 0x9f)) return false;
            const input = if (field == .password) &self.password else &self.confirmation;
            input.append(bytes) catch {
                self.revoke();
                return false;
            };
            return true;
        }

        /// Transfers a locked, single-use frame to the trusted private pipe
        /// owner, which must call channel.free even if delivery fails. Only the
        /// worker can validate the fields or report successful authentication.
        pub fn takeSubmission(self: *Self, permit: Permit, source: Source, now: u64) ![]u8 {
            if (!self.matches(permit) or source != .physical_seat) return error.NotAuthorized;
            self.expire(now);
            if (self.phase != .visible) return error.NotAuthorized;
            defer self.revoke();
            return channel.encode(self.worker, .submit, self.password.value(), self.confirmation.value());
        }

        /// Synchronous on physical focus loss, worker disconnect, topology
        /// change, dismissal or consumption. Never reopen on a timeout.
        pub fn revoke(self: *Self) void {
            if (self.phase == .idle or self.phase == .retiring) return;
            self.phase = .retiring;
            self.guard.cancelPrompt();
            self.password.clear();
            self.confirmation.clear();
        }

        pub fn trackProtected(self: *Self, permit: Permit, slot: u6, serial: Serial) bool {
            const bit = @as(u64, 1) << slot;
            if (backend != .classic or !self.matches(permit) or self.phase != .sealing or
                self.remaining & bit == 0 or self.protected_serial[slot] != null) return false;
            self.protected_serial[slot] = serial;
            self.unreleased |= bit;
            return true;
        }

        // The host must revoke before reporting release. A clear is never
        // a clean frame. Retain the old serial to reject a replay.
        pub fn released(self: *Self, permit: Permit, slot: u6, serial: Serial) void {
            if (!self.matches(permit) or self.phase != .retiring or
                self.protected_serial[slot] != serial) return;
            self.unreleased &= ~(@as(u64, 1) << slot);
            self.finish();
        }

        /// Record a successful prompt-free submission after detaching the
        /// modal. Retrying a discarded frame replaces the expected serial.
        pub fn replacement(self: *Self, permit: Permit, slot: u6, serial: Serial) void {
            if (!self.matches(permit) or self.phase != .retiring) return;
            if (backend == .clint and serial == 0) return;
            if (self.protected_serial[slot]) |old| {
                if (serial <= old) return; // Refuse wrap within this transaction.
            }
            if (self.remaining & (@as(u64, 1) << slot) != 0) self.clean[slot] = serial;
        }

        pub fn presented(self: *Self, permit: Permit, slot: u6, serial: Serial, success: bool) void {
            if (!self.matches(permit) or self.phase != .retiring or self.clean[slot] != serial) return;
            self.clean[slot] = null;
            if (!success) return;
            self.remaining &= ~(@as(u64, 1) << slot);
            self.finish();
        }

        /// Independent of presentation. The backend has drained old reads,
        /// GPU fences and retained copies, including preview and IPC caches.
        pub fn resourcesGone(self: *Self, permit: Permit) void {
            if (!self.matches(permit) or self.phase != .retiring) return;
            self.drained = true;
            self.finish();
        }

        fn finish(self: *Self) void {
            if (self.remaining == 0 and self.unreleased == 0 and self.drained) self.phase = .idle;
        }
    };
}
