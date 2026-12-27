// Private qualification observer. A decoded or painted image alone is not
// evidence that it reached an output.
const std = @import("std");
pub const Scope = struct {
    revision: u64,
    epoch: u64,
    layout: u64,
};

const Pending = struct { ticket: u64, head: c_uint, scope: Scope };
pub const State = struct {
    painted: ?u64 = null,
    presented: ?Scope = null,
    pending: [16]?Pending = @splat(null),
    next: usize = 0,

    pub fn paint(self: *State, revision: ?u64) void {
        if (self.painted == revision) return;
        self.painted = revision;
        self.presented = null;
        self.pending = @splat(null);
    }

    pub fn ready(self: *const State, scope: Scope) bool {
        return self.painted == scope.revision and
            if (self.presented) |p| std.meta.eql(p, scope) else false;
    }

    pub fn needs(self: *const State, scope: Scope) bool {
        return self.painted == scope.revision and !self.ready(scope);
    }

    pub fn submitted(self: *State, ticket: u64, head: c_uint, scope: Scope) void {
        if (ticket == 0 or !self.needs(scope)) return;
        self.pending[self.next] = .{ .ticket = ticket, .head = head, .scope = scope };
        self.next = (self.next + 1) % self.pending.len;
    }

    // A successful synchronous initial modeset installs the rendered
    // scanout buffer without an asynchronous flip event. Like Classic's
    // successful output commit, it is sufficient for wallpaper readiness,
    // not for a wait_for_frame timestamp or a requested presentation.
    pub fn modeset(self: *State, scope: Scope) bool {
        if (!self.needs(scope)) return false;
        self.presented = scope;
        self.pending = @splat(null);
        return true;
    }

    pub fn present(self: *State, ticket: u64, head: c_uint, scope: Scope) bool {
        if (!self.needs(scope)) return false;
        for (&self.pending) |*slot| {
            const p = slot.* orelse continue;
            if (p.ticket != ticket or p.head != head) continue;
            slot.* = null;
            if (!std.meta.eql(p.scope, scope)) return false;
            return self.modeset(scope);
        }
        return false;
    }
};

test "native read IPC wallpaper readiness requires a matching presented image and live scope" {
    const t = std.testing;
    var state: State = .{};
    const initial: Scope = .{ .revision = 1, .epoch = 2, .layout = 3 };
    try t.expect(!state.needs(initial));
    state.paint(1);
    try t.expect(state.needs(initial) and !state.ready(initial));
    state.submitted(10, 1, initial);
    state.submitted(11, 1, initial);
    try t.expect(!state.ready(initial)); // submission alone is not presentation
    try t.expect(!state.present(10, 0, initial));
    try t.expect(!state.present(9, 1, initial));
    try t.expect(state.present(10, 1, initial)); // earlier accepted flip, later discarded
    try t.expect(state.ready(initial));
    try t.expect(!state.present(11, 1, initial));
    var new = initial;
    new.layout = 4;
    try t.expect(!state.ready(new));
    state.submitted(12, 0, new);
    new.epoch = 3;
    try t.expect(!state.present(12, 0, new));
    state.submitted(13, 0, new);
    state.paint(2);
    try t.expect(!state.present(13, 0, new));
    new.revision = 2;
    state.submitted(14, 0, new);
    try t.expect(state.present(14, 0, new));
    state.paint(null);
    try t.expect(!state.ready(new));
    try t.expect(!state.modeset(new)); // trial or fallback without painted image
    state.paint(2);
    try t.expect(state.modeset(new)); // accepted synchronous rendered scanout
    try t.expect(state.ready(new) and !state.modeset(new));
}
