//! Pure config-read receipt and preview ownership. The config lane owns
//! reads and reports only completed work, not queued requests.
const std = @import("std");

pub const Outcome = struct {
    generation: u64 = 1,
    last_error: ?[]const u8 = null,

    pub fn loaded(self: *Outcome, result: anyerror!void) void {
        if (result) |_| {
            self.generation += 1;
            self.last_error = null;
        } else |err| self.last_error = @errorName(err);
    }
};

/// Whose preview counts. A session lasts until its client ends it or leaves,
/// another client starts one, or the file is read again. Reading happens on
/// the worker in order, so steps of one session arrive in order; a step of an
/// earlier session is dropped.
pub const Preview = struct {
    client: ?u64 = null,
    ticket: u64 = 0,
    // Every accepted preview step, not only a new owner. An explicit read
    // must not revoke a newer preview enqueued behind it by the same client.
    revision: u64 = 0,
    /// The session whose text is on the screen. It stays there until another
    /// text or the file replaces it, also after its session ended.
    shown: ?u64 = null,

    /// The ticket for `client`'s next step. It counts from `begin` on.
    pub fn next(self: Preview, client: u64) u64 {
        return if (self.client == client) self.ticket else self.ticket + 1;
    }

    pub fn begin(self: *Preview, client: u64) void {
        self.ticket = self.next(client);
        self.client = client;
        self.revision +%= 1;
    }

    pub fn end(self: *Preview, client: u64) bool {
        if (self.client != client) return false;
        self.client = null;
        return true;
    }

    pub fn replaceSaved(self: *Preview, revision: u64) void {
        self.shown = null;
        if (self.revision == revision) self.client = null;
    }

    pub fn shows(self: Preview, ticket: u64) bool {
        return self.client != null and self.ticket == ticket;
    }

    /// The current session's text cannot be read. True: an earlier session's
    /// is still shown, and nobody is left to take it down.
    pub fn failed(self: Preview) bool {
        const shown = self.shown orelse return false;
        return shown != self.ticket;
    }
};

test "native config preview drops steps of a session that ended" {
    const t = std.testing;
    var preview_state: Preview = .{};
    // A leaves while its text is still being read, and B has started since.
    const first = started(&preview_state, 1);
    try t.expect(preview_state.shows(first) and preview_state.end(1));
    try t.expect(!preview_state.shows(first));
    const second = started(&preview_state, 2);
    try t.expect(!preview_state.shows(first) and preview_state.shows(second));
    try t.expect(!preview_state.end(1) and preview_state.shows(second));
    // One drag is one session: a slow machine still shows its steps.
    try t.expectEqual(second, started(&preview_state, 2));
    // B replaced without ending, then the file was read again.
    const third = started(&preview_state, 3);
    try t.expect(!preview_state.shows(second) and preview_state.shows(third));
    preview_state.client = null;
    try t.expect(!preview_state.shows(third));
    try t.expect(started(&preview_state, 3) != third and !preview_state.shows(third));
}

test "native config preview keeps the owner of what is shown" {
    const t = std.testing;
    var state: Preview = .{};
    const first = started(&state, 1);
    state.shown = first;
    // B's step could not be queued: A still ends its own preview.
    try t.expect(state.next(2) != first and state.shows(first));
    // One unreadable step of A's own drag leaves the last good one, and A.
    try t.expect(!state.failed() and state.end(1));
    // B took over but cannot be read: A's text has to go.
    state.shown = started(&state, 1);
    _ = started(&state, 2);
    try t.expect(state.failed() and !state.end(1));
    // The same with a session between them that never got to the screen.
    _ = started(&state, 3);
    try t.expect(state.failed());
    // Nothing shown, nothing to take down.
    state.shown = null;
    try t.expect(!state.failed());
}

fn started(state: *Preview, client: u64) u64 {
    const ticket = state.next(client);
    state.begin(client);
    std.debug.assert(state.ticket == ticket);
    return ticket;
}

test "native read IPC reload generation follows actual completion" {
    var state: Outcome = .{};
    const t = std.testing;
    try t.expectEqual(@as(u64, 1), state.generation);
    state.loaded(error.InvalidConfig);
    try t.expectEqual(@as(u64, 1), state.generation);
    try t.expectEqualStrings("InvalidConfig", state.last_error.?);
    state.loaded({});
    try t.expectEqual(@as(u64, 2), state.generation);
    try t.expect(state.last_error == null);
}

test "native read IPC explicit reload cannot orphan a newer preview" {
    var state: Preview = .{};
    const t = std.testing;
    const first = started(&state, 9);
    state.shown = first;
    const revision = state.revision;
    // A newer step by the same owner arrived while the explicit read ran.
    _ = started(&state, 9);
    state.replaceSaved(revision);
    try t.expect(state.shows(first) and state.shown == null);
    state.shown = first;
    state.replaceSaved(state.revision);
    try t.expect(!state.shows(first) and state.shown == null);
}
