//! Policy for session lifecycle notifications, not an authentication source.
//! This module never unlocks a vault or sends a bus/process request.
const std = @import("std");

pub const Event = enum {
    desktop_confirmed_unlocked,
    screen_locked,
    suspended,
    compositor_lost,
    bus_lost,
    session_ended,
};
pub const Action = enum { none, lock_and_retire, stop_locked };
pub const Ticket = struct { generation: u64 };

pub const Guard = struct {
    generation: u64 = 0,
    interactive: bool = false,
    ended: bool = false,
    prompt_pending: bool = false,
    vault_authenticated: bool = false,

    /// Every uncertain session state forces a lock, even if the previous
    /// compositor reported an unlocked desktop. Resuming does not unlock it.
    pub fn event(self: *Guard, value: Event) Action {
        if (self.ended) return .stop_locked;
        switch (value) {
            .desktop_confirmed_unlocked => {
                self.interactive = true;
                return .none;
            },
            .session_ended => {
                self.ended = true;
                self.invalidate();
                return .stop_locked;
            },
            .screen_locked, .suspended, .compositor_lost, .bus_lost => {
                self.invalidate();
                return .lock_and_retire;
            },
        }
    }

    /// Apply only the defensive side of a trusted session notification.
    /// The vault remains independently responsible for authentication.
    pub fn enforce(self: *Guard, state: anytype, value: Event) Action {
        const action = self.event(value);
        if (action != .none) state.lock();
        return action;
    }

    fn invalidate(self: *Guard) void {
        self.interactive = false;
        self.prompt_pending = false;
        self.vault_authenticated = false;
    }

    /// Only an explicit local interaction during a verified interactive
    /// session may begin; neither resume nor session login grants auth.
    pub fn beginPrompt(self: *Guard) ?Ticket {
        if (!self.interactive or self.ended or self.prompt_pending or self.vault_authenticated or
            self.generation == std.math.maxInt(u64)) return null;
        self.generation += 1;
        self.prompt_pending = true;
        return .{ .generation = self.generation };
    }

    /// This records a result only from the separately authenticated vault.
    /// No session event, stale ticket, failure or arbitrary client input can
    /// produce an authenticated result through this policy.
    pub fn completeLocal(self: *Guard, ticket: Ticket, authenticated_store: bool) bool {
        if (self.ended or !self.interactive or !self.prompt_pending or ticket.generation != self.generation) return false;
        self.prompt_pending = false;
        self.vault_authenticated = authenticated_store;
        return authenticated_store;
    }

    pub fn cancelPrompt(self: *Guard) void {
        self.prompt_pending = false;
    }
};

test "fresh login and ordinary resume allow only a new local prompt, never an unlocked vault" {
    var guard: Guard = .{};
    try std.testing.expect(!guard.vault_authenticated);
    try std.testing.expect(guard.beginPrompt() == null);
    try std.testing.expectEqual(Action.none, guard.event(.desktop_confirmed_unlocked));
    try std.testing.expect(!guard.vault_authenticated);
    const ticket = guard.beginPrompt().?;
    try std.testing.expect(!guard.completeLocal(ticket, false));
    try std.testing.expect(!guard.vault_authenticated);
    const retry = guard.beginPrompt().?;
    try std.testing.expect(!guard.completeLocal(ticket, true));
    try std.testing.expect(guard.completeLocal(retry, true));
    try std.testing.expect(guard.vault_authenticated);
}

test "each lock or uncertainty event retires in-progress consent and authenticates nothing on resume" {
    for ([_]Event{ .screen_locked, .suspended, .compositor_lost, .bus_lost }) |value| {
        var guard: Guard = .{};
        _ = guard.event(.desktop_confirmed_unlocked);
        const ticket = guard.beginPrompt().?;
        try std.testing.expectEqual(Action.lock_and_retire, guard.event(value));
        try std.testing.expect(!guard.completeLocal(ticket, true));
        try std.testing.expect(guard.beginPrompt() == null);
        _ = guard.event(.desktop_confirmed_unlocked);
        try std.testing.expect(!guard.vault_authenticated);
        const next = guard.beginPrompt().?;
        try std.testing.expect(!guard.completeLocal(ticket, true));
        try std.testing.expect(guard.completeLocal(next, true));
        try std.testing.expectEqual(Action.lock_and_retire, guard.event(value));
        try std.testing.expect(!guard.vault_authenticated);
    }
}

test "cancel, duplicate completion and session end cannot reuse consent" {
    var guard: Guard = .{};
    _ = guard.event(.desktop_confirmed_unlocked);
    const first = guard.beginPrompt().?;
    guard.cancelPrompt();
    try std.testing.expect(!guard.completeLocal(first, true));
    const second = guard.beginPrompt().?;
    try std.testing.expect(guard.completeLocal(second, true));
    try std.testing.expect(!guard.completeLocal(second, true));
    try std.testing.expectEqual(Action.stop_locked, guard.event(.session_ended));
    try std.testing.expectEqual(Action.stop_locked, guard.event(.desktop_confirmed_unlocked));
    try std.testing.expect(!guard.vault_authenticated);
    try std.testing.expect(guard.beginPrompt() == null);
}
